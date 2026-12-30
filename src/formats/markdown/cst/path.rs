//! Tree traversal, heading slug computation, and path resolution for the Markdown CST
//! (`#![forbid(unsafe_code)]`, `no_std + alloc`).

use alloc::string::String;
use alloc::vec::Vec;

use crate::model::cst::SyntaxKind as SK;
use crate::model::cst::driver::EditStep;
use crate::model::cst::layout::EditError;
use crate::model::cst::tree::{ChildId, CstTree, NodeId};

use super::super::block::{SlugDedupTable, derive_hash_seed};
use super::super::inline_fast::{InlineScratch, extract_plain_text};
use super::{
    ITEM_PLAIN, LIST_OL, LIST_UL, MdTarget, SK_CODE_BLOCK, SK_CODE_BODY, SK_CODE_LANG, SK_FM_BODY,
    SK_FRONTMATTER, SK_HEADING, SK_HEADING_TEXT, SK_LINK, SK_LINK_HREF, SK_LINK_TEXT,
    SK_LINK_TITLE, SK_LIST, SK_LIST_ITEM, SK_MD_DOC, SK_PARAGRAPH, SK_SECTION, SK_SECTION_BODY,
    SK_TABLE, SK_TABLE_BODY, SK_TABLE_CELL, SK_TABLE_HEAD, SK_TABLE_ROW, SK_TASK_CHECK, doc_node,
    first_direct_child_of_kind, is_kind, node_text_string,
};

#[inline]
pub(super) fn section_heading_node(tree: &CstTree, sec: NodeId) -> Option<NodeId> {
    first_direct_child_of_kind(tree, sec, SK_HEADING)
}

#[inline]
pub(super) fn section_heading_text_node(tree: &CstTree, sec: NodeId) -> Option<NodeId> {
    let hd = section_heading_node(tree, sec)?;
    first_direct_child_of_kind(tree, hd, SK_HEADING_TEXT)
}

#[inline]
pub(super) fn section_body_node(tree: &CstTree, sec: NodeId) -> Option<NodeId> {
    first_direct_child_of_kind(tree, sec, SK_SECTION_BODY)
}

#[inline]
pub(super) fn scope_children(tree: &CstTree, scope: NodeId) -> &[ChildId] {
    if is_kind(tree, scope, SK_SECTION)
        && let Some(body) = section_body_node(tree, scope)
    {
        return tree.children_of(body);
    }
    tree.children_of(scope)
}

#[inline]
pub(super) fn first_child_of_kind(tree: &CstTree, scope: NodeId, kind: SK) -> Option<NodeId> {
    scope_children(tree, scope)
        .iter()
        .find_map(|c| c.as_node().filter(|&n| is_kind(tree, n, kind)))
}

#[inline]
pub(super) fn first_child_matching(
    tree: &CstTree,
    scope: NodeId,
    mut pred: impl FnMut(NodeId) -> bool,
) -> Option<NodeId> {
    scope_children(tree, scope)
        .iter()
        .find_map(|c| c.as_node().filter(|&n| pred(n)))
}

pub(super) fn direct_children_of_kind(tree: &CstTree, scope: NodeId, kind: SK) -> Vec<NodeId> {
    scope_children(tree, scope)
        .iter()
        .filter_map(|c| c.as_node().filter(|&n| is_kind(tree, n, kind)))
        .collect()
}

/// Zero-allocation (for depth <= 64) preorder search returning the `n`-th descendant matching `pred`.
pub(super) fn nth_descendant_preorder(
    tree: &CstTree,
    root: NodeId,
    mut n: usize,
    mut pred: impl FnMut(NodeId) -> bool,
) -> Option<NodeId> {
    let start = if is_kind(tree, root, SK_SECTION) {
        section_body_node(tree, root)?
    } else {
        root
    };
    let mut inline = [(NodeId::NONE, 0usize); 64];
    inline[0] = (start, 0);
    let mut len = 1usize;
    let mut spill: Vec<(NodeId, usize)> = Vec::new();
    loop {
        let (parent, idx) = if !spill.is_empty() {
            spill.last_mut().unwrap()
        } else if len > 0 {
            &mut inline[len - 1]
        } else {
            return None;
        };
        let kids = tree.children_of(*parent);
        if *idx >= kids.len() {
            if !spill.is_empty() {
                spill.pop();
            } else {
                len -= 1;
            }
            continue;
        }
        let c = kids[*idx];
        *idx += 1;
        if let Some(cn) = c.as_node() {
            if pred(cn) {
                if n == 0 {
                    return Some(cn);
                }
                n -= 1;
            }
            if !tree.children_of(cn).is_empty() {
                if spill.is_empty() && len < inline.len() {
                    inline[len] = (cn, 0);
                    len += 1;
                } else {
                    spill.push((cn, 0));
                }
            }
        }
    }
}

#[inline]
pub(super) fn first_descendant_of_kind(tree: &CstTree, root: NodeId, kind: SK) -> Option<NodeId> {
    nth_descendant_preorder(tree, root, 0, |n| is_kind(tree, n, kind))
}

fn collect_descendants_preorder(
    tree: &CstTree,
    root: NodeId,
    mut pred: impl FnMut(NodeId) -> bool,
) -> Vec<NodeId> {
    let mut out = Vec::new();
    let mut stack: Vec<NodeId> = scope_children(tree, root)
        .iter()
        .rev()
        .filter_map(|c| c.as_node())
        .collect();
    while let Some(nid) = stack.pop() {
        if pred(nid) {
            out.push(nid);
        }
        for c in tree.children_of(nid).iter().rev() {
            if let Some(cn) = c.as_node() {
                stack.push(cn);
            }
        }
    }
    out
}

/// Computes `(NodeId, plain_title, deduped_slug)` for all sections in document preorder.
fn compute_all_section_slugs(tree: &CstTree) -> Vec<(NodeId, String, String)> {
    let Some(doc) = doc_node(tree) else {
        return Vec::new();
    };
    let all = collect_descendants_preorder(tree, doc, |n| is_kind(tree, n, SK_SECTION));
    let seed = derive_hash_seed(0, tree.source().len(), tree.source().as_bytes());
    let mut slugs = SlugDedupTable::new(all.len().max(8), seed);
    let mut scratch: Option<InlineScratch> = None;
    let mut out = Vec::with_capacity(all.len());
    for sec in all {
        let raw = section_heading_text_node(tree, sec)
            .map(|tn| node_text_string(tree, tn))
            .unwrap_or_default();
        let trimmed = raw.trim();
        let title = if trimmed.is_empty() {
            String::new()
        } else {
            let sc = scratch.get_or_insert_with(InlineScratch::new);
            let mut plain = String::with_capacity(trimmed.len());
            extract_plain_text(sc, trimmed, None, None, &mut plain);
            plain
        };
        let (so, sl) = slugs.intern_title(&title);
        let slug = String::from(slugs.get_str(so, sl));
        out.push((sec, title, slug));
    }
    out
}

fn is_descendant_of(tree: &CstTree, mut node: NodeId, ancestor: NodeId) -> bool {
    while !node.is_none() {
        let p = tree.parent_of(node);
        if p == ancestor {
            return true;
        }
        node = p;
    }
    false
}

/// Finds a section matching `key` by deduplicated GFM slug or exact/case-insensitive heading title.
fn find_section_by_slug_or_title(
    tree: &CstTree,
    scope: NodeId,
    key: &str,
    include_siblings_of_first: bool,
) -> Option<NodeId> {
    let all = compute_all_section_slugs(tree);
    let matches_key =
        |title: &str, slug: &str| slug == key || title == key || title.eq_ignore_ascii_case(key);
    // 1. Direct child sections of `scope` in O(1) parent check per section.
    let direct_parent = if is_kind(tree, scope, SK_SECTION) {
        section_body_node(tree, scope).unwrap_or(scope)
    } else {
        scope
    };
    for &(nid, ref title, ref slug) in &all {
        if tree.parent_of(nid) == direct_parent && matches_key(title, slug) {
            return Some(nid);
        }
    }
    // 2. Any descendant section inside `scope`.
    for &(nid, ref title, ref slug) in &all {
        if is_descendant_of(tree, nid, scope) && matches_key(title, slug) {
            return Some(nid);
        }
    }
    // 3. When `scope` is the first section sibling (e.g. `.section.details`), check siblings + self.
    if include_siblings_of_first && is_kind(tree, scope, SK_SECTION) {
        let parent = tree.parent_of(scope);
        for &(nid, ref title, ref slug) in &all {
            if (nid == scope || tree.parent_of(nid) == parent) && matches_key(title, slug) {
                return Some(nid);
            }
        }
    }
    None
}

pub(super) fn same_kind_siblings(tree: &CstTree, nid: NodeId) -> Vec<NodeId> {
    let Some(n) = tree.node(nid) else {
        return Vec::new();
    };
    let parent = tree.parent_of(nid);
    if parent.is_none() {
        return Vec::new();
    }
    let kind = n.syntax_kind();
    let meta = n.meta;
    tree.children_of(parent)
        .iter()
        .filter_map(|c| {
            c.as_node().filter(|&cn| {
                tree.node(cn).is_some_and(|x| {
                    x.syntax_kind() == kind
                        && match kind {
                            SK_LIST | SK_TABLE_CELL => x.meta == meta,
                            _ => true,
                        }
                })
            })
        })
        .collect()
}

fn is_heading_tag(k: &str) -> Option<u8> {
    match k {
        "h1" => Some(1),
        "h2" => Some(2),
        "h3" => Some(3),
        "h4" => Some(4),
        "h5" => Some(5),
        "h6" => Some(6),
        _ => None,
    }
}

#[inline]
pub(super) fn find_link_child(tree: &CstTree, link: NodeId, kind: SK) -> Option<NodeId> {
    first_direct_child_of_kind(tree, link, kind)
}

#[inline]
pub(super) fn find_task_check(tree: &CstTree, item: NodeId) -> Option<NodeId> {
    first_direct_child_of_kind(tree, item, SK_TASK_CHECK)
}

fn table_header_col_index(tree: &CstTree, row_nid: NodeId, col_name: &str) -> Option<usize> {
    let tbody = tree.parent_of(row_nid);
    let table = if is_kind(tree, tbody, SK_TABLE_BODY) || is_kind(tree, tbody, SK_TABLE_HEAD) {
        tree.parent_of(tbody)
    } else {
        tbody
    };
    let thead = first_direct_child_of_kind(tree, table, SK_TABLE_HEAD)?;
    let hrow = first_direct_child_of_kind(tree, thead, SK_TABLE_ROW)?;
    let mut col_idx = 0usize;
    for c in tree.children_of(hrow) {
        if let Some(cell) = c.as_node().filter(|&n| is_kind(tree, n, SK_TABLE_CELL)) {
            let txt = node_text_string(tree, cell);
            let t = txt.trim();
            if t == col_name || t.eq_ignore_ascii_case(col_name) {
                return Some(col_idx);
            }
            col_idx += 1;
        }
    }
    None
}

#[inline]
fn nth_direct_child_of_kind(tree: &CstTree, scope: NodeId, kind: SK, n: usize) -> Option<NodeId> {
    scope_children(tree, scope)
        .iter()
        .filter_map(|c| c.as_node().filter(|&nid| is_kind(tree, nid, kind)))
        .nth(n)
}

pub(super) fn resolve_single_node_step(
    tree: &CstTree,
    cur: NodeId,
    step: EditStep<'_>,
) -> Result<MdTarget, EditError> {
    let kind = tree.kind_of(cur).ok_or(EditError::InvalidTarget)?;
    match (kind, step) {
        // --- Document root & Section shared shortcuts ---
        (SK_MD_DOC, EditStep::Key("frontmatter")) => {
            first_direct_child_of_kind(tree, cur, SK_FRONTMATTER)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_MD_DOC | SK_SECTION, EditStep::Key("sections")) => Ok(MdTarget::Sections(cur)),
        (SK_MD_DOC | SK_SECTION, EditStep::Key("tables")) => Ok(MdTarget::Tables(cur)),
        (SK_MD_DOC | SK_SECTION, EditStep::Key("tasks")) => Ok(MdTarget::Tasks(cur)),
        (SK_MD_DOC | SK_SECTION, EditStep::Key("links")) => Ok(MdTarget::Links(cur)),
        (SK_MD_DOC | SK_SECTION, EditStep::Key("section")) => {
            first_child_of_kind(tree, cur, SK_SECTION)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_MD_DOC | SK_SECTION, EditStep::Key("table")) => {
            first_child_of_kind(tree, cur, SK_TABLE)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_MD_DOC | SK_SECTION | SK_LIST_ITEM, EditStep::Key("ul")) => {
            first_child_matching(tree, cur, |n| {
                tree.node(n)
                    .is_some_and(|x| x.syntax_kind() == SK_LIST && x.meta == LIST_UL)
            })
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound)
        }
        (SK_MD_DOC | SK_SECTION | SK_LIST_ITEM, EditStep::Key("ol")) => {
            first_child_matching(tree, cur, |n| {
                tree.node(n)
                    .is_some_and(|x| x.syntax_kind() == SK_LIST && x.meta == LIST_OL)
            })
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound)
        }
        (SK_MD_DOC | SK_SECTION, EditStep::Key("p")) => {
            first_child_of_kind(tree, cur, SK_PARAGRAPH)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_MD_DOC | SK_SECTION, EditStep::Key("pre" | "code")) => {
            first_child_of_kind(tree, cur, SK_CODE_BLOCK)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_MD_DOC | SK_SECTION | SK_HEADING | SK_LIST_ITEM, EditStep::Key("a")) => {
            first_descendant_of_kind(tree, cur, SK_LINK)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }

        // --- Section-specific keys ---
        (SK_SECTION, EditStep::Key("heading" | "title" | "@data-title"))
        | (SK_SECTION, EditStep::Attr("data-title")) => section_heading_text_node(tree, cur)
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),
        (SK_SECTION, EditStep::Key("body" | "content")) => section_body_node(tree, cur)
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),
        (SK_SECTION, EditStep::Key(k)) if is_heading_tag(k).is_some() => {
            let want = is_heading_tag(k).unwrap();
            let hd = section_heading_node(tree, cur).ok_or(EditError::NotFound)?;
            let lvl = (tree.node(hd).map_or(0, |n| n.meta) & 0xFF) as u8;
            if lvl == want {
                Ok(MdTarget::Node(hd))
            } else {
                Err(EditError::NotFound)
            }
        }
        (SK_SECTION, EditStep::Key(k)) => find_section_by_slug_or_title(tree, cur, k, true)
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),
        (SK_MD_DOC, EditStep::Key(k)) => find_section_by_slug_or_title(tree, cur, k, false)
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),

        // --- Heading ---
        (SK_HEADING, EditStep::Key("#text" | "text" | "title")) => {
            first_direct_child_of_kind(tree, cur, SK_HEADING_TEXT)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }

        // --- Frontmatter ---
        (SK_FRONTMATTER, EditStep::Key("#text" | "body" | "text")) => {
            first_direct_child_of_kind(tree, cur, SK_FM_BODY)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_FRONTMATTER, EditStep::Key("@lang") | EditStep::Attr("lang")) => {
            Ok(MdTarget::FmLang(cur))
        }

        // --- Table ---
        (SK_TABLE, EditStep::Key("thead" | "headers")) => {
            first_direct_child_of_kind(tree, cur, SK_TABLE_HEAD)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_TABLE, EditStep::Key("tbody" | "rows")) => {
            first_direct_child_of_kind(tree, cur, SK_TABLE_BODY)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_TABLE, EditStep::Key("tr")) => first_direct_child_of_kind(tree, cur, SK_TABLE_BODY)
            .and_then(|tb| first_direct_child_of_kind(tree, tb, SK_TABLE_ROW))
            .or_else(|| {
                first_direct_child_of_kind(tree, cur, SK_TABLE_HEAD)
                    .and_then(|th| first_direct_child_of_kind(tree, th, SK_TABLE_ROW))
            })
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),
        (SK_TABLE_HEAD | SK_TABLE_BODY, EditStep::Key("tr")) => {
            first_direct_child_of_kind(tree, cur, SK_TABLE_ROW)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_TABLE_HEAD, EditStep::Key("th")) => {
            let row =
                first_direct_child_of_kind(tree, cur, SK_TABLE_ROW).ok_or(EditError::NotFound)?;
            first_direct_child_of_kind(tree, row, SK_TABLE_CELL)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_TABLE_HEAD, EditStep::Index(i)) => {
            let row =
                first_direct_child_of_kind(tree, cur, SK_TABLE_ROW).ok_or(EditError::NotFound)?;
            nth_direct_child_of_kind(tree, row, SK_TABLE_CELL, i)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_TABLE_BODY, EditStep::Index(i)) => nth_direct_child_of_kind(tree, cur, SK_TABLE_ROW, i)
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),
        (SK_TABLE_ROW, EditStep::Key("td" | "th" | "cell")) => {
            first_direct_child_of_kind(tree, cur, SK_TABLE_CELL)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_TABLE_ROW, EditStep::Key(col_name)) => {
            let idx = table_header_col_index(tree, cur, col_name).ok_or(EditError::NotFound)?;
            nth_direct_child_of_kind(tree, cur, SK_TABLE_CELL, idx)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_TABLE_CELL | SK_PARAGRAPH, EditStep::Key("#text" | "text")) => Ok(MdTarget::Node(cur)),
        (SK_TABLE_CELL | SK_PARAGRAPH, EditStep::Key("a")) => {
            first_direct_child_of_kind(tree, cur, SK_LINK)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }

        // --- Lists & Task Items ---
        (SK_LIST, EditStep::Key("li")) => first_direct_child_of_kind(tree, cur, SK_LIST_ITEM)
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),
        (SK_LIST_ITEM, EditStep::Key("input" | "checkbox" | "checked")) => {
            find_task_check(tree, cur)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_LIST_ITEM, EditStep::Key("@data-task") | EditStep::Attr("data-task")) => {
            let ck = find_task_check(tree, cur).ok_or(EditError::NotFound)?;
            Ok(MdTarget::TaskAttr {
                check: ck,
                attr: "data-task",
            })
        }
        (SK_LIST_ITEM, EditStep::Key("@checked") | EditStep::Attr("checked")) => {
            let ck = find_task_check(tree, cur).ok_or(EditError::NotFound)?;
            Ok(MdTarget::TaskAttr {
                check: ck,
                attr: "checked",
            })
        }
        (SK_LIST_ITEM, EditStep::Key("#text" | "text")) => Ok(MdTarget::ListItemText(cur)),
        (SK_LIST_ITEM, EditStep::Key("p")) => {
            Ok(first_direct_child_of_kind(tree, cur, SK_PARAGRAPH)
                .map_or(MdTarget::Node(cur), MdTarget::Node))
        }
        (SK_TASK_CHECK, EditStep::Key("@checked") | EditStep::Attr("checked")) => {
            Ok(MdTarget::TaskAttr {
                check: cur,
                attr: "checked",
            })
        }
        (SK_TASK_CHECK, EditStep::Key("@data-task") | EditStep::Attr("data-task")) => {
            Ok(MdTarget::TaskAttr {
                check: cur,
                attr: "data-task",
            })
        }

        // --- Links ---
        (SK_LINK, EditStep::Key("@href" | "href" | "url") | EditStep::Attr("href")) => {
            find_link_child(tree, cur, SK_LINK_HREF)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }
        (SK_LINK, EditStep::Key("@title" | "title") | EditStep::Attr("title")) => {
            if let Some(tn) = find_link_child(tree, cur, SK_LINK_TITLE) {
                Ok(MdTarget::Node(tn))
            } else {
                Ok(MdTarget::LinkAttr {
                    link: cur,
                    attr: "title",
                })
            }
        }
        (SK_LINK, EditStep::Key("#text" | "text" | "label")) => {
            find_link_child(tree, cur, SK_LINK_TEXT)
                .or_else(|| find_link_child(tree, cur, SK_LINK_HREF))
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }

        // --- Code Blocks ---
        (SK_CODE_BLOCK, EditStep::Key("code")) => Ok(MdTarget::Node(cur)),
        (
            SK_CODE_BLOCK,
            EditStep::Key("@lang" | "@data-lang" | "lang") | EditStep::Attr("lang" | "data-lang"),
        ) => first_direct_child_of_kind(tree, cur, SK_CODE_LANG)
            .map(MdTarget::Node)
            .ok_or(EditError::NotFound),
        (SK_CODE_BLOCK, EditStep::Key("#text" | "text" | "body")) => {
            first_direct_child_of_kind(tree, cur, SK_CODE_BODY)
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)
        }

        // --- Same-kind sibling indexing (matches TreeTape/DiffValue repeated elements) ---
        (
            SK_SECTION | SK_TABLE | SK_TABLE_ROW | SK_TABLE_CELL | SK_LIST | SK_LIST_ITEM
            | SK_PARAGRAPH | SK_LINK | SK_CODE_BLOCK,
            EditStep::Index(i),
        ) => {
            let sibs = same_kind_siblings(tree, cur);
            if sibs.first() == Some(&cur) {
                sibs.get(i)
                    .copied()
                    .map(MdTarget::Node)
                    .ok_or(EditError::NotFound)
            } else {
                Err(EditError::NotFound)
            }
        }
        _ => Err(EditError::NotFound),
    }
}

/// Resolves a full Markdown edit path (`&[EditStep]`), handling both `TreeTape`-aligned paths
/// and plural shortcuts (`sections`, `tables`, `tasks`, `links`).
pub(crate) fn resolve_md_path(
    tree: &CstTree,
    steps: &[EditStep<'_>],
) -> Result<MdTarget, EditError> {
    let doc = doc_node(tree).ok_or(EditError::InvalidTarget)?;
    let mut cur = MdTarget::Node(doc);
    for (idx, &step) in steps.iter().enumerate() {
        let is_last = idx + 1 == steps.len();
        cur = match cur {
            MdTarget::Node(nid) => resolve_single_node_step(tree, nid, step)?,
            MdTarget::Sections(scope) => match step {
                EditStep::Index(i) => {
                    nth_descendant_preorder(tree, scope, i, |n| is_kind(tree, n, SK_SECTION))
                        .map(MdTarget::Node)
                        .ok_or(EditError::NotFound)?
                }
                EditStep::Key(slug_or_title) => {
                    find_section_by_slug_or_title(tree, scope, slug_or_title, false)
                        .map(MdTarget::Node)
                        .ok_or(EditError::NotFound)?
                }
                _ => return Err(EditError::NotFound),
            },
            MdTarget::Tables(scope) => match step {
                EditStep::Index(i) => {
                    nth_descendant_preorder(tree, scope, i, |n| is_kind(tree, n, SK_TABLE))
                        .map(MdTarget::Node)
                        .ok_or(EditError::NotFound)?
                }
                _ => return Err(EditError::NotFound),
            },
            MdTarget::Tasks(scope) => match step {
                EditStep::Index(i) => nth_descendant_preorder(tree, scope, i, |n| {
                    tree.node(n)
                        .is_some_and(|x| x.syntax_kind() == SK_LIST_ITEM && x.meta != ITEM_PLAIN)
                })
                .map(MdTarget::Node)
                .ok_or(EditError::NotFound)?,
                _ => return Err(EditError::NotFound),
            },
            MdTarget::Links(scope) => match step {
                EditStep::Index(i) => {
                    nth_descendant_preorder(tree, scope, i, |n| is_kind(tree, n, SK_LINK))
                        .map(MdTarget::Node)
                        .ok_or(EditError::NotFound)?
                }
                _ => return Err(EditError::NotFound),
            },
            MdTarget::FmLang(_)
            | MdTarget::LinkAttr { .. }
            | MdTarget::TaskAttr { .. }
            | MdTarget::ListItemText(_) => {
                if !is_last {
                    return Err(EditError::InvalidTarget);
                }
                return Err(EditError::NotFound);
            }
        };
    }
    Ok(cur)
}

/// Converts a resolved [`MdTarget`] into a live [`NodeId`] suitable for `EditSession::resolve`.
pub(crate) fn md_target_node(tree: &CstTree, target: MdTarget) -> Result<NodeId, EditError> {
    match target {
        MdTarget::Node(n)
        | MdTarget::Sections(n)
        | MdTarget::Tables(n)
        | MdTarget::Tasks(n)
        | MdTarget::Links(n)
        | MdTarget::FmLang(n)
        | MdTarget::ListItemText(n) => Ok(n),
        MdTarget::LinkAttr { link, attr } => {
            if attr == "title" && find_link_child(tree, link, SK_LINK_TITLE).is_none() {
                return Err(EditError::NotFound);
            }
            Ok(link)
        }
        MdTarget::TaskAttr { check, attr } => {
            if attr == "checked"
                && tree.token_bytes(tree.first_token(check).ok_or(EditError::NotFound)?) == b" "
            {
                return Err(EditError::NotFound);
            }
            Ok(check)
        }
    }
}
