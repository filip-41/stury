//! Pure `no_std` CSS `pup`-style [`DisplaySuffix`] extraction helpers over immutable [`TreeTape`]s.

use alloc::string::String;
use alloc::vec::Vec;
use core::fmt::Write as _;

use crate::ir::nav::DisplaySuffix;
use crate::model::{Node, NodeKind, TreeTape};

use super::index::{collect_descendant_text, decode_node_str, elem_tag_qname};

#[cfg(feature = "__columnar")]
use crate::model::columnar::ScalarValue;
#[cfg(feature = "__columnar")]
use crate::model::node_flags;
#[cfg(feature = "__columnar")]
use alloc::boxed::Box;

const MAX_DISPLAY_DEPTH: usize = 1024;

#[inline]
fn node_lossy(tape: &TreeTape<'_>, n: Node) -> String {
    tape.raw_bytes(n)
        .map(|b| String::from_utf8_lossy(b).into_owned())
        .unwrap_or_default()
}

#[cfg(feature = "__columnar")]
type ElemParts = (String, Vec<(String, String)>, usize, usize);

#[cfg(feature = "__columnar")]
fn elem_parts(tape: &TreeTape<'_>, idx: usize, scratch: &mut Vec<u8>) -> Option<ElemParts> {
    let nodes = tape.nodes();
    let &n = nodes
        .get(idx)
        .filter(|n| n.kind() == Some(NodeKind::Element))?;
    let end = idx.saturating_add(n.n() as usize).min(nodes.len());
    let fc = tape.first_content(idx as u32);
    let tag = String::from_utf8_lossy(elem_tag_qname(tape, idx as u32)).into_owned();
    let attrs = (idx + 2..fc.saturating_sub(1))
        .step_by(2)
        .map(|cur| {
            (
                tape.decode_string_lossy(nodes[cur], scratch),
                node_lossy(tape, nodes[cur + 1]),
            )
        })
        .collect();
    Some((tag, attrs, fc, end))
}

/// Extracts the concatenated text content of `tape` node `idx` (matching CSS `text{}`).
#[must_use]
pub fn node_text(tape: &TreeTape<'_>, idx: usize) -> String {
    let Some(&n) = tape.nodes().get(idx) else {
        return String::new();
    };
    match n.kind() {
        Some(NodeKind::Text | NodeKind::Attr) => node_lossy(tape, n),
        Some(NodeKind::String) => tape.decode_string_lossy(n, &mut Vec::new()),
        _ if n.is_container() => {
            let mut out = String::new();
            collect_descendant_text(tape, idx as u32, &mut out);
            out
        }
        _ => String::new(),
    }
}

/// Extracts attribute `name` from element node `idx` (matching CSS `attr{name}`), returning
/// `None` if `idx` is not an element or does not carry attribute `name`.
#[must_use]
fn node_attr(tape: &TreeTape<'_>, idx: usize, name: &str) -> Option<String> {
    let nodes = tape.nodes();
    if nodes.get(idx)?.kind() != Some(NodeKind::Element) {
        return None;
    }
    let fc = tape.first_content(idx as u32);
    (idx + 2..fc.saturating_sub(1))
        .step_by(2)
        .find(|&cur| decode_node_str(tape, nodes[cur]) == name)
        .map(|cur| node_lossy(tape, nodes[cur + 1]))
}

/// Serializes `tape` node `idx` as HTML/XML markup (matching CSS `html{}`).
#[must_use]
pub(crate) fn node_html(tape: &TreeTape<'_>, idx: usize) -> String {
    let mut out = String::new();
    let mut scratch = Vec::new();
    elem_html_depth(tape, idx, &mut scratch, 0, &mut out);
    out
}

fn elem_html_depth(
    tape: &TreeTape<'_>,
    idx: usize,
    scratch: &mut Vec<u8>,
    depth: usize,
    out: &mut String,
) {
    if depth >= MAX_DISPLAY_DEPTH {
        return;
    }
    let nodes = tape.nodes();
    let Some(&n) = nodes
        .get(idx)
        .filter(|n| n.kind() == Some(NodeKind::Element))
    else {
        match nodes.get(idx).and_then(|n| n.kind()) {
            Some(NodeKind::Text | NodeKind::Attr) => {
                if let Some(b) = tape.raw_bytes(nodes[idx]) {
                    out.push_str(&String::from_utf8_lossy(b));
                }
            }
            Some(NodeKind::String) => out.push_str(&tape.decode_string_lossy(nodes[idx], scratch)),
            _ => out.push_str(&node_text(tape, idx)),
        }
        return;
    };
    let end = idx.saturating_add(n.n() as usize).min(nodes.len());
    let fc = tape.first_content(idx as u32);
    let tag = String::from_utf8_lossy(elem_tag_qname(tape, idx as u32)).into_owned();
    out.push('<');
    out.push_str(&tag);
    for cur in (idx + 2..fc.saturating_sub(1)).step_by(2) {
        let k = tape.decode_string_lossy(nodes[cur], scratch);
        out.push(' ');
        out.push_str(&k);
        out.push_str("=\"");
        if let Some(vb) = tape.raw_bytes(nodes[cur + 1]) {
            for ch in String::from_utf8_lossy(vb).chars() {
                match ch {
                    '&' => out.push_str("&amp;"),
                    '"' => out.push_str("&quot;"),
                    _ => out.push(ch),
                }
            }
        }
        out.push('"');
    }
    out.push('>');
    let mut cur = fc;
    while cur < end {
        match nodes[cur].kind() {
            Some(NodeKind::Element) => elem_html_depth(tape, cur, scratch, depth + 1, out),
            Some(NodeKind::Text) => {
                if let Some(b) = tape.raw_bytes(nodes[cur]) {
                    out.push_str(&String::from_utf8_lossy(b));
                }
            }
            _ => {}
        }
        cur = tape.next_sibling(cur);
    }
    let _ = write!(out, "</{tag}>");
}

/// Extracts a text/attribute/HTML string for `tape` node `idx` under `suffix`.
///
/// Returns `Some` for `DisplaySuffix::Text`, `DisplaySuffix::Attr(_)` (when present), and
/// `DisplaySuffix::Html`, and `None` for `DisplaySuffix::Json` / `DisplaySuffix::Default` or
/// out-of-bounds handles.
#[must_use]
pub fn extract_display_text(
    tape: &TreeTape<'_>,
    idx: usize,
    suffix: &DisplaySuffix,
) -> Option<String> {
    if idx >= tape.nodes().len() {
        return None;
    }
    match suffix {
        DisplaySuffix::Text => Some(node_text(tape, idx)),
        DisplaySuffix::Attr(name) => node_attr(tape, idx, name),
        DisplaySuffix::Html => Some(node_html(tape, idx)),
        DisplaySuffix::Json | DisplaySuffix::Table | DisplaySuffix::Default => None,
    }
}

/// Extracts rows from an HTML `<table>` (or `<thead>`/`<tbody>`/`<tr>`) element at `idx`
/// (matching CSS `table{}`).
///
/// When header cells (`<th>`) are present in `<thead>` or the first row, each subsequent row is
/// emitted as a `ScalarValue::Struct` keyed by trimmed header names; otherwise each row is a
/// `ScalarValue::List` of trimmed cell strings.
#[cfg(feature = "__columnar")]
fn node_table_rows(tape: &TreeTape<'_>, idx: usize) -> Vec<ScalarValue> {
    let nodes = tape.nodes();
    let Some(&root) = nodes
        .get(idx)
        .filter(|n| n.kind() == Some(NodeKind::Element))
    else {
        return Vec::new();
    };
    let end = idx.saturating_add(root.n() as usize).min(nodes.len());
    let mut raw_rows: Vec<(bool, Vec<String>)> = Vec::new();
    let mut i = idx;
    while i < end {
        let n = nodes[i];
        if n.kind() == Some(NodeKind::Element)
            && elem_tag_qname(tape, i as u32).eq_ignore_ascii_case(b"tr")
        {
            let tr_end = i.saturating_add(n.n() as usize).min(end);
            let (mut cells, mut all_th) = (Vec::new(), true);
            let mut c = i + 2;
            while c < tr_end {
                if nodes[c].kind() == Some(NodeKind::Element) {
                    let ctag = elem_tag_qname(tape, c as u32);
                    if ctag.eq_ignore_ascii_case(b"td") || ctag.eq_ignore_ascii_case(b"th") {
                        all_th &= ctag.eq_ignore_ascii_case(b"th");
                        cells.push(node_text(tape, c).trim().into());
                    }
                    c = tape.next_sibling(c);
                } else {
                    c += 1;
                }
            }
            if !cells.is_empty() {
                raw_rows.push((all_th, cells));
            }
            i = tape.next_sibling(i);
            continue;
        }
        i += 1;
    }
    if raw_rows.is_empty() {
        return Vec::new();
    }
    if raw_rows[0].0 && raw_rows.len() > 1 {
        let hdrs = raw_rows.remove(0).1;
        return raw_rows
            .into_iter()
            .map(|(_, cells)| {
                ScalarValue::Struct(
                    (0..hdrs.len().max(cells.len()))
                        .map(|ci| {
                            let k = hdrs
                                .get(ci)
                                .filter(|s| !s.is_empty())
                                .cloned()
                                .unwrap_or_else(|| alloc::format!("col_{ci}"));
                            (
                                k.into_boxed_str(),
                                ScalarValue::Utf8(cells.get(ci).cloned().unwrap_or_default()),
                            )
                        })
                        .collect(),
                )
            })
            .collect();
    }
    raw_rows
        .into_iter()
        .map(|(_, cells)| ScalarValue::List(cells.into_iter().map(ScalarValue::Utf8).collect()))
        .collect()
}

/// Converts `tape` element `idx` into its `pup`-style JSON struct (`tag`, attributes, `text`,
/// `children`), falling back to [`TreeTape::to_scalar`] for non-element nodes.
#[cfg(feature = "__columnar")]
#[must_use]
pub fn node_pup_json(tape: &TreeTape<'_>, idx: usize) -> ScalarValue {
    elem_pup_depth(tape, idx, &mut Vec::new(), 0)
}

#[cfg(feature = "__columnar")]
fn elem_pup_depth(
    tape: &TreeTape<'_>,
    idx: usize,
    scratch: &mut Vec<u8>,
    depth: usize,
) -> ScalarValue {
    if depth >= MAX_DISPLAY_DEPTH {
        return ScalarValue::Null;
    }
    let Some((tag, attrs, mut cur, end)) = elem_parts(tape, idx, scratch) else {
        return if idx < tape.nodes().len() {
            tape.to_scalar(idx)
        } else {
            ScalarValue::Null
        };
    };
    let mut fields = Vec::with_capacity(attrs.len() + 3);
    fields.push((Box::from("tag"), ScalarValue::Utf8(tag)));
    fields.extend(
        attrs
            .into_iter()
            .map(|(k, v)| (k.into_boxed_str(), ScalarValue::Utf8(v))),
    );
    let nodes = tape.nodes();
    let (mut txt, mut kids) = (String::new(), Vec::new());
    while cur < end {
        let cn = nodes[cur];
        match cn.kind() {
            Some(NodeKind::Element) => kids.push(elem_pup_depth(tape, cur, scratch, depth + 1)),
            Some(NodeKind::Text) if (cn.flags() & node_flags::IS_WS_ONLY) == 0 => {
                txt.push_str(&node_lossy(tape, cn));
            }
            _ => {}
        }
        cur = tape.next_sibling(cur);
    }
    if !txt.is_empty() {
        fields.push((Box::from("text"), ScalarValue::Utf8(txt)));
    }
    if !kids.is_empty() {
        fields.push((Box::from("children"), ScalarValue::List(kids)));
    }
    ScalarValue::Struct(fields)
}

/// Extracts the scalar representation of a single matched node `idx` from `tape` according to
/// `suffix` (`text{}`, `attr{name}`, `html{}`, `json{}`, or `Default`).
///
/// Returns `None` when `idx` is out of bounds (including virtual namespace handles) or when
/// `DisplaySuffix::Attr(name)` is requested on a node that does not carry attribute `name`.
#[cfg(feature = "__columnar")]
#[must_use]
pub fn extract_display_node(
    tape: &TreeTape<'_>,
    idx: usize,
    suffix: &DisplaySuffix,
) -> Option<ScalarValue> {
    if idx >= tape.nodes().len() {
        return None;
    }
    match suffix {
        DisplaySuffix::Text | DisplaySuffix::Attr(_) | DisplaySuffix::Html => {
            extract_display_text(tape, idx, suffix).map(ScalarValue::Utf8)
        }
        DisplaySuffix::Json => Some(node_pup_json(tape, idx)),
        DisplaySuffix::Table => Some(ScalarValue::List(node_table_rows(tape, idx))),
        DisplaySuffix::Default => Some(tape.to_scalar(idx)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{Node, NodeRole};

    fn build_sample_tape() -> TreeTape<'static> {
        static SRC: &[u8] = b"dividmainahrefhttps://exhispan!";
        // Offsets in SRC:
        // "div": 0..3
        // "id": 3..5
        // "main": 5..9
        // "a": 9..10
        // "href": 10..14
        // "https://ex": 14..24
        // "hi": 24..26
        // "span": 26..30
        // "!": 30..31
        let nodes = alloc::vec![
            Node::new_raw(0, 12, NodeKind::Element, NodeRole::Value, 0), // 0: <div>
            Node::new_raw(0, 3, NodeKind::String, NodeRole::Value, 0),   // 1: "div"
            Node::new_raw(3, 2, NodeKind::String, NodeRole::Key, 0),     // 2: "id"
            Node::new_raw(5, 4, NodeKind::Attr, NodeRole::Value, 0),     // 3: "main"
            Node::new_raw(0, 5, NodeKind::Element, NodeRole::Value, 0),  // 4: <a>
            Node::new_raw(9, 1, NodeKind::String, NodeRole::Value, 0),   // 5: "a"
            Node::new_raw(10, 4, NodeKind::String, NodeRole::Key, 0),    // 6: "href"
            Node::new_raw(14, 10, NodeKind::Attr, NodeRole::Value, 0),   // 7: "https://ex"
            Node::new_raw(24, 2, NodeKind::Text, NodeRole::Value, 0),    // 8: "hi"
            Node::new_raw(0, 3, NodeKind::Element, NodeRole::Value, 0),  // 9: <span>
            Node::new_raw(26, 4, NodeKind::String, NodeRole::Value, 0),  // 10: "span"
            Node::new_raw(30, 1, NodeKind::Text, NodeRole::Value, 0),    // 11: "!"
        ];
        TreeTape::from_parallel_parts(SRC, nodes, Vec::new(), Vec::new(), 0)
    }

    #[test]
    fn display_suffix_text_attr_html_work_no_std() {
        let tape = build_sample_tape();
        assert_eq!(node_text(&tape, 0), "hi!");
        assert_eq!(node_text(&tape, 4), "hi");
        assert_eq!(node_attr(&tape, 0, "id").as_deref(), Some("main"));
        assert_eq!(node_attr(&tape, 0, "missing"), None);
        assert_eq!(node_attr(&tape, 4, "href").as_deref(), Some("https://ex"));
        assert_eq!(
            node_html(&tape, 0),
            "<div id=\"main\"><a href=\"https://ex\">hi</a><span>!</span></div>"
        );
        assert_eq!(
            extract_display_text(&tape, 4, &DisplaySuffix::Attr(String::from("href"))).as_deref(),
            Some("https://ex")
        );
        assert_eq!(extract_display_text(&tape, 999, &DisplaySuffix::Text), None);
    }

    #[test]
    fn node_html_escapes_attr_quotes_and_ampersands() {
        static SRC: &[u8] = b"atitlea & \"b\"";
        let nodes = alloc::vec![
            Node::new_raw(0, 4, NodeKind::Element, NodeRole::Value, 0),
            Node::new_raw(0, 1, NodeKind::String, NodeRole::Value, 0),
            Node::new_raw(1, 5, NodeKind::String, NodeRole::Key, 0),
            Node::new_raw(6, 7, NodeKind::Attr, NodeRole::Value, 0),
        ];
        let tape = TreeTape::from_parallel_parts(SRC, nodes, Vec::new(), Vec::new(), 0);
        assert_eq!(
            node_html(&tape, 0),
            "<a title=\"a &amp; &quot;b&quot;\"></a>"
        );
    }
}
