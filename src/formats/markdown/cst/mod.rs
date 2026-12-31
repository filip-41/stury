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
use alloc::vec::Vec;

use crate::host::NeverCancel;
use crate::model::TreeTape;
use crate::model::cst::driver::{
    CstEditDriver, DeleteOutcome, EditStep, FactEdit, FactSelector, InsertSpec, PatchPlan,
    PatchReq, PatchStep, Position, ValueSpec, impl_driver_delegates, parse_canonical_index,
    patch_caps,
};
use crate::model::cst::editor::{BatchEditor, TapeProvenance};
use crate::model::cst::layout::EditError;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId};
use crate::model::cst::trivia::CommentPolicy;
use crate::model::cst::{CstLimitError, SyntaxKind as SK, TokenKind as TK};
use crate::model::facts::TreeFacts;

use super::{MarkdownError, MarkdownOptions};

pub(crate) use edit::{
    apply_md_delete, apply_md_delete_fact, apply_md_insert, apply_md_set, apply_md_set_fact,
    set_frontmatter_lang,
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

pub(super) fn node_text_string(tree: &CstTree, nid: NodeId) -> String {
    let mut buf = Vec::new();
    tree.render_subtree_into(nid, &mut buf);
    String::from_utf8_lossy(&buf).into_owned()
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

/// Maps a Markdown frontmatter language tag to its enabled inner [`crate::model::format::FormatId`].
#[inline]
#[allow(clippy::match_single_binding)]
pub(crate) fn frontmatter_format(lang: &str) -> Option<crate::model::format::FormatId> {
    match lang {
        #[cfg(feature = "fmt-yaml")]
        "yaml" => Some(crate::model::format::FormatId::Yaml),
        #[cfg(feature = "fmt-config")]
        "toml" => Some(crate::model::format::FormatId::Toml),
        #[cfg(feature = "fmt-json")]
        "json" => Some(crate::model::format::FormatId::Json),
        _ => None,
    }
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
    impl_driver_delegates!(
        fn parse(&self, src: SourceBuf) -> Result<CstTree, EditError> = parse_markdown_cst(src);
        fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EditError> = super::validate_markdown(bytes, &MarkdownOptions::default(), &NeverCancel).map_err(map_md_err);
        fn project_tape<'t>(&self, tree: &'t CstTree) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> = project_markdown_tape(tree);
        fn root_value_node(&self, tree: &CstTree) -> Option<NodeId> = doc_node(tree).or_else(|| Some(tree.root()));
        fn resolve_step(&self, tree: &mut CstTree, cur: NodeId, step: EditStep<'_>) -> Result<NodeId, EditError> = md_target_node(tree, path::resolve_single_node_step(tree, cur, step)?);
        fn set(&self, tree: &mut CstTree, target: ChildId, value: ValueSpec) -> Result<(), EditError> = edit::set_node_value(tree, target.as_node().ok_or(EditError::InvalidTarget)?, value);
        fn replace_raw(&self, tree: &mut CstTree, target: ChildId, raw: &str) -> Result<(), EditError> = edit::replace_node_raw(tree, target.as_node().ok_or(EditError::InvalidTarget)?, raw);
        fn insert(&self, tree: &mut CstTree, container: ChildId, pos: Position, spec: InsertSpec) -> Result<NodeId, EditError> = apply_md_insert(tree, MdTarget::Node(container.as_node().ok_or(EditError::InvalidTarget)?), pos, spec);
        fn delete(&self, tree: &mut CstTree, target: ChildId, _policy: CommentPolicy) -> Result<DeleteOutcome, EditError> = { edit::delete_node(tree, target.as_node().ok_or(EditError::InvalidTarget)?)?; Ok(DeleteOutcome::default()) };
        fn reorder(&self, _tree: &mut CstTree, _container: ChildId, _new_order: &[usize]) -> Result<(), EditError> = Err(EditError::LayoutConflict);
        fn set_fact(&self, tree: &mut CstTree, target: ChildId, fact: FactEdit) -> Result<(), EditError> = apply_md_set_fact(tree, MdTarget::Node(target.as_node().ok_or(EditError::InvalidTarget)?), fact);
        fn delete_fact(&self, tree: &mut CstTree, target: ChildId, selector: FactSelector) -> Result<(), EditError> = apply_md_delete_fact(tree, MdTarget::Node(target.as_node().ok_or(EditError::InvalidTarget)?), selector);
        fn flow_to_block(&self, _tree: &mut CstTree, _target: ChildId, _indent: usize, _tab: bool) -> Result<(), EditError> = Err(EditError::LayoutConflict);
        fn patch_caps(&self) -> u8 = patch_caps::SPECIAL_SEG | patch_caps::MULTI_STEP;
        fn is_virtual_leaf_seg(&self, seg: &str) -> bool = seg.starts_with('@') || seg == "#text";
    );

    fn rename(&self, tree: &mut CstTree, target: ChildId, new_key: &str) -> Result<(), EditError> {
        let nid = target.as_node().ok_or(EditError::InvalidTarget)?;
        if is_kind(tree, nid, SK_SECTION) {
            let ht = path::section_heading_text_node(tree, nid).ok_or(EditError::InvalidTarget)?;
            return edit::set_node_value(tree, ht, ValueSpec::String(String::from(new_key)));
        }
        Err(EditError::InvalidTarget)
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
        _tree: &CstTree,
        _nid: NodeId,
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
        Ok(PatchPlan::Default)
    }
}

#[cfg(test)]
mod tests {
    use alloc::format;

    use super::*;
    use crate::model::cst::editor::apply_edits;

    fn parse_tree(md: &str) -> CstTree {
        let src = SourceBuf::from_utf8(md.as_bytes().to_vec()).expect("utf8");
        parse_markdown_cst(src).expect("parse_markdown_cst")
    }

    fn md_resolve(tree: &CstTree, path: &str) -> Result<MdTarget, EditError> {
        let steps: Vec<EditStep<'_>> = path
            .split('/')
            .map(|seg| {
                if let Some(a) = seg.strip_prefix('@') {
                    EditStep::Attr(a)
                } else if let Ok(i) = seg.parse::<usize>() {
                    EditStep::Index(i)
                } else {
                    EditStep::Key(seg)
                }
            })
            .collect();
        resolve_md_path(tree, &steps)
    }

    fn md_set_str(tree: &mut CstTree, path: &str, s: &str) -> Result<(), EditError> {
        let tgt = md_resolve(tree, path)?;
        apply_md_set(tree, tgt, ValueSpec::String(String::from(s)))
    }

    fn rendered(tree: &CstTree) -> String {
        String::from_utf8(tree.render()).unwrap()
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
        md_set_str(&mut tree, "tables/0/rows/0/Status", "Shipped|v2").unwrap();
        let edits = tree.render_edits();
        assert_eq!(edits.len(), 1, "expected 1 minimal splice: {edits:?}");
        let out = apply_edits(md.as_bytes(), &edits);
        assert_eq!(
            core::str::from_utf8(&out).unwrap(),
            md.replace(
                "| Alpha | Pending | keep me |",
                "| Alpha | Shipped\\|v2 | keep me |",
            )
        );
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
        let t0 = md_resolve(&tree, "tasks/0").unwrap();
        let t1 = md_resolve(&tree, "tasks/1").unwrap();
        apply_md_set(&mut tree, t0, ValueSpec::Bool(true)).unwrap();
        apply_md_set(&mut tree, t1, ValueSpec::Bool(false)).unwrap();
        md_set_str(&mut tree, "tasks/2", "checked").unwrap();
        let edits = tree.render_edits();
        assert_eq!(
            edits.len(),
            3,
            "each checkbox should be a 1-byte edit: {edits:?}"
        );
        for e in &edits {
            assert_eq!((e.end - e.start, e.replacement.len()), (1, 1));
        }
        assert_eq!(
            rendered(&tree),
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
        md_set_str(&mut tree, "links/0/href", "https://new.example/v2").unwrap();
        md_set_str(&mut tree, "links/0/text", "New Docs").unwrap();
        md_set_str(&mut tree, "links/0/title", "v2").unwrap();
        assert_eq!(
            rendered(&tree),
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
        md_set_str(
            &mut tree,
            "sections/install/body",
            "Run `cargo install stury`.",
        )
        .unwrap();
        md_set_str(&mut tree, "sections/faq/heading", "Questions").unwrap();
        let legacy = md_resolve(&tree, "sections/legacy").unwrap();
        apply_md_delete(&mut tree, legacy).unwrap();
        let overview = md_resolve(&tree, "sections/overview").unwrap();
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
        assert_eq!(
            rendered(&tree),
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

    #[test]
    fn duplicate_slugs_setext_autolinks_url_spaces_and_code_blocks() {
        let md = concat!(
            "Title\r\n=====\r\n\r\n",
            "## Notes\r\n\r\nFirst note with [a](https://old.example) and <https://auto.old>.\r\n\r\n",
            "## Notes\r\n\r\nSecond note.\r\n\r\n",
            "```python\r\nprint(1)\r\n```\r\n",
        );
        let mut tree = parse_tree(md);
        md_set_str(&mut tree, "sections/0/heading", "Renamed").unwrap();
        md_set_str(&mut tree, "sections/notes-1/body", "Updated second.").unwrap();
        md_set_str(&mut tree, "links/0/href", "https://example.com/my page").unwrap();
        let l0 = md_resolve(&tree, "links/0").unwrap();
        apply_md_set_fact(
            &mut tree,
            l0,
            FactEdit::XmlAttr {
                name: String::from("title"),
                value: String::from("My Page"),
            },
        )
        .unwrap();
        md_set_str(&mut tree, "links/1/href", "https://auto.new").unwrap();
        assert!(md_resolve(&tree, "sections/notes-1/pre").is_err());

        let out = rendered(&tree);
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

        let l0_again = md_resolve(&tree, "links/0").unwrap();
        apply_md_delete_fact(
            &mut tree,
            l0_again,
            FactSelector::XmlAttr(String::from("title")),
        )
        .unwrap();
        assert!(rendered(&tree).contains("[a](<https://example.com/my page>)"));

        let mut ctree = parse_tree("# Code\n\n```js\nconst x = 1;\n```\n\nFooter.\n");
        md_set_str(&mut ctree, "section/pre/lang", "ts").unwrap();
        md_set_str(&mut ctree, "section/pre/body", "const x: number = 2;").unwrap();
        assert_eq!(
            rendered(&ctree),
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
        assert!(
            md_resolve(&tree, "links/1").is_err(),
            "links inside fenced/indented code blocks in list items must not be SK_LINK"
        );
        md_set_str(&mut tree, "links/0/href", "https://updated.example").unwrap();
        let out = rendered(&tree);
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
        let (t0, t1) = (
            md_resolve(&tree, "tasks/0").unwrap(),
            md_resolve(&tree, "tasks/1").unwrap(),
        );
        apply_md_set(&mut tree, t0, ValueSpec::Bool(true)).unwrap();
        apply_md_set(&mut tree, t1, ValueSpec::Bool(false)).unwrap();
        assert_eq!(rendered(&tree), "- - [x] Task\n- - [ ] Done\n");
    }

    #[test]
    fn empty_atx_heading_prepends_space_on_set() {
        let md = "#\n\nBody.\n";
        let mut tree = parse_tree(md);
        assert_eq!(tree.render(), md.as_bytes());
        md_set_str(&mut tree, "sections/0/heading", "Hello").unwrap();
        assert_eq!(rendered(&tree), "# Hello\n\nBody.\n");
        md_set_str(&mut tree, "sections/0/heading", "World").unwrap();
        assert_eq!(rendered(&tree), "# World\n\nBody.\n");
    }

    #[test]
    fn link_href_validation_and_trailing_backslash_escaping() {
        let md =
            "See [a](https://a.example) and [b](<https://b.example>) and <https://c.example>.\n";
        let mut tree = parse_tree(md);
        for (path, bad) in [
            ("links/0/href", "https://a.example\nbad"),
            ("links/1/href", "https://b.example\rbad"),
            ("links/2/href", "https://c.example/has space"),
            ("links/2/href", "https://c.example/\x01"),
            ("links/2/href", ""),
        ] {
            assert_eq!(
                md_set_str(&mut tree, path, bad),
                Err(EditError::UnspellableValue)
            );
        }
        md_set_str(&mut tree, "links/0/href", "https://a.example/dir\\").unwrap();
        md_set_str(&mut tree, "links/1/href", "https://b.example/dir\\").unwrap();
        assert_eq!(
            rendered(&tree),
            "See [a](<https://a.example/dir\\\\>) and [b](<https://b.example/dir\\\\>) and <https://c.example>.\n"
        );
    }

    #[test]
    fn set_list_item_text_preserves_nested_sublist() {
        let md = "- [ ] Parent item\n  - Child one\n  - Child two\n- Second top\n";
        let mut tree = parse_tree(md);
        md_set_str(&mut tree, "tasks/0/text", "Updated parent").unwrap();
        assert_eq!(
            rendered(&tree),
            "- [ ] Updated parent\n  - Child one\n  - Child two\n- Second top\n"
        );
    }

    #[test]
    fn frontmatter_lang_mutation_updates_delimiters_and_rejects_invalid() {
        let mut tree = parse_tree("---\ntitle: Hi\n---\n\n# Body\n");
        assert_eq!(
            md_set_str(&mut tree, "frontmatter/@lang", "xml"),
            Err(EditError::UnspellableValue)
        );
        md_set_str(&mut tree, "frontmatter/@lang", "toml").unwrap();
        assert_eq!(rendered(&tree), "+++\ntitle: Hi\n+++\n\n# Body\n");
        assert_eq!(frontmatter_info(&tree).unwrap().lang, "toml");
    }

    #[test]
    fn adversarial_100kib_inline_link_scans_run_in_linear_time() {
        let n = 100 * 1024;
        for (idx, input) in [
            "[".repeat(n),
            format!("{}{}", "[".repeat(n / 2), "]".repeat(n / 2)),
            format!("{}[ok](https://ok.example)", "[".repeat(n)),
            "<".repeat(n),
            "<a".repeat(n / 2),
            "` ".repeat(n / 2),
            "[a](".repeat(n / 4),
            "[a](u \"".repeat(n / 7),
        ]
        .iter()
        .enumerate()
        {
            let tree = parse_tree(input);
            assert_eq!(
                tree.render(),
                input.as_bytes(),
                "roundtrip mismatch on adversarial case {idx}"
            );
        }
        let tree = parse_tree(&format!("{}[ok](https://ok.example)\n", "[".repeat(n)));
        assert!(
            md_resolve(&tree, "links/0").is_ok(),
            "valid trailing link after 100 KiB unmatched `[` must still be indexed"
        );
    }

    #[test]
    fn provenance_does_not_steal_later_cst_nodes_across_blockquote_loose_list_or_reflink() {
        use crate::model::NodeKind as NK;
        use crate::model::cst::editor::TapeProvenance;

        let collect_direct_mapped = |md: &str, tag: &[u8]| -> Vec<(Option<SK>, String)> {
            let tree = parse_tree(md);
            let (tape, _, prov) = parse::project_markdown_tape(&tree).unwrap();
            tape.nodes()
                .iter()
                .enumerate()
                .filter_map(|(i, n)| {
                    (n.kind() == Some(NK::Element)
                        && tape.nodes().get(i + 1).and_then(|&t| tape.raw_bytes(t)) == Some(tag))
                    .then(|| match prov[i] {
                        TapeProvenance::Direct(cid) => cid
                            .as_node()
                            .map(|nid| (tree.kind_of(nid), node_text_string(&tree, nid))),
                        _ => None,
                    })
                    .flatten()
                })
                .collect()
        };

        let h1 = collect_direct_mapped("> # Quoted\n\n# Real\n", b"h1");
        assert_eq!(h1.len(), 2);
        assert_ne!(
            h1[0].0,
            Some(SK_HEADING),
            "blockquote heading must not steal real SK_HEADING"
        );
        assert_eq!(h1[1].0, Some(SK_HEADING));
        assert!(h1[1].1.contains("Real"));

        let ps = collect_direct_mapped("- one\n\n- two\n\nAfter list.\n", b"p");
        assert_eq!(ps.len(), 3);
        assert_eq!(
            (ps[0].0, ps[1].0, ps[2].0),
            (Some(SK_LIST_ITEM), Some(SK_LIST_ITEM), Some(SK_PARAGRAPH))
        );
        assert!(ps[2].1.contains("After list."));

        let links = collect_direct_mapped(
            "See [r][ref] and [i](https://i.test).\n\n[ref]: https://r.test\n",
            b"a",
        );
        assert_eq!(links.len(), 2);
        assert_ne!(
            links[0].0,
            Some(SK_LINK),
            "ref-link must not steal inline SK_LINK"
        );
        assert_eq!(links[1].0, Some(SK_LINK));
        assert!(links[1].1.contains("https://i.test"));
    }

    #[test]
    fn code_lang_code_body_and_link_text_breakout_guards() {
        let mut bt = parse_tree("```rust\nlet x = 1;\n```\n");
        assert_eq!(
            md_set_str(&mut bt, "pre/lang", "rs`bad"),
            Err(EditError::UnspellableValue)
        );
        let mut tilde = parse_tree("~~~rust\nlet x = 1;\n~~~\n");
        md_set_str(&mut tilde, "pre/lang", "rs`ok").unwrap();
        assert!(rendered(&tilde).starts_with("~~~rs`ok\n"));

        md_set_str(&mut bt, "pre/body", "before\n```\nafter").unwrap();
        let rendered_bt = rendered(&bt);
        assert!(rendered_bt.starts_with("````rust\n"), "{rendered_bt}");
        assert!(rendered_bt.ends_with("\n````\n"), "{rendered_bt}");

        let mut ind = parse_tree("    old()\n");
        md_set_str(&mut ind, "pre/body", "line1\nline2").unwrap();
        assert_eq!(rendered(&ind), "    line1\n    line2\n");

        let mut lnk = parse_tree("[old](https://example.com)\n");
        assert_eq!(
            md_set_str(&mut lnk, "links/0/text", "a\n\nb"),
            Err(EditError::UnspellableValue)
        );
        md_set_str(&mut lnk, "links/0/text", r"a[b]c\]d\").unwrap();
        let out_lnk = rendered(&lnk);
        assert_eq!(
            out_lnk,
            r"[a\[b\]c\\\]d\\](https://example.com)".to_owned() + "\n"
        );
        let (reparsed, _) = super::super::parse_markdown(out_lnk.as_bytes()).unwrap();
        let saw_a = reparsed
            .nodes()
            .iter()
            .enumerate()
            .filter(|(i, n)| {
                n.kind() == Some(crate::model::NodeKind::Element)
                    && reparsed
                        .nodes()
                        .get(i + 1)
                        .and_then(|&t| reparsed.raw_bytes(t))
                        == Some(b"a")
            })
            .count();
        assert_eq!(saw_a, 1);
    }
}
