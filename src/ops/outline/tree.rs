//! Breadth-first budget-constrained [`TreeTape`] structural summarizer.

use alloc::collections::{BTreeMap, BTreeSet, VecDeque};
use alloc::format;
use alloc::string::String;
use alloc::vec::Vec;

use crate::model::pointer::push_seg;
use crate::model::write::write_json_escaped_str;
use crate::model::{DocElemRoots, Node, NodeKind, NodeRole, TreeTape};

use super::{
    OutlineEntry, OutlineKind, OutlineOptions, OutlineReport, PathStyle, sanitize_preview,
    truncate_to_utf8_budget,
};

fn is_ident(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn push_escaped_key(out: &mut String, key: &str) {
    let mut buf = Vec::with_capacity(key.len() + 2);
    write_json_escaped_str(key.as_bytes(), false, &mut buf);
    if let Ok(s) = core::str::from_utf8(&buf) {
        out.push_str(s);
    }
}

pub(crate) fn root_path(style: PathStyle) -> String {
    match style {
        PathStyle::Jq => String::from("."),
        PathStyle::Sq => String::from("input"),
        PathStyle::JsonPointer => String::new(),
    }
}

pub(crate) fn join_key(parent: &str, key: &str, style: PathStyle) -> String {
    let mut out = String::with_capacity(parent.len() + key.len() + 4);
    match style {
        PathStyle::Jq => {
            if parent == "." {
                out.push('.');
            } else {
                out.push_str(parent);
                out.push('.');
            }
            if is_ident(key) {
                out.push_str(key);
            } else {
                push_escaped_key(&mut out, key);
            }
        }
        PathStyle::Sq => {
            out.push_str(parent);
            out.push('.');
            if is_ident(key) {
                out.push_str(key);
            } else {
                push_escaped_key(&mut out, key);
            }
        }
        PathStyle::JsonPointer => {
            out.push_str(parent);
            push_seg(&mut out, key);
        }
    }
    out
}

pub(crate) fn join_index(parent: &str, idx: usize, style: PathStyle) -> String {
    match style {
        PathStyle::Jq | PathStyle::Sq => format!("{parent}[{idx}]"),
        PathStyle::JsonPointer => format!("{parent}/{idx}"),
    }
}

pub(crate) fn node_type_name(node: Node) -> &'static str {
    match node.kind() {
        Some(NodeKind::Null) => "null",
        Some(NodeKind::True | NodeKind::False) => "bool",
        Some(NodeKind::Int) => "int",
        Some(NodeKind::Uint) => "uint",
        Some(NodeKind::Float) => "float",
        Some(NodeKind::Number) => "number",
        Some(NodeKind::Date32) => "date",
        Some(NodeKind::Timestamp64) => "timestamp",
        Some(NodeKind::Decimal64) => "decimal",
        Some(NodeKind::Bytes) => "bytes",
        Some(NodeKind::String | NodeKind::Text | NodeKind::Attr) => "string",
        Some(NodeKind::Array) => "array",
        Some(NodeKind::Object) => "object",
        Some(NodeKind::Element) => "element",
        Some(NodeKind::Document) => "document",
        Some(NodeKind::Comment) => "comment",
        Some(NodeKind::Pi) => "pi",
        Some(NodeKind::Doctype) => "doctype",
        None => "unknown",
    }
}

fn scalar_preview(
    tape: &TreeTape<'_>,
    idx: usize,
    max_bytes: usize,
    scratch: &mut Vec<u8>,
) -> Option<String> {
    let node = *tape.nodes().get(idx)?;
    match node.kind()? {
        NodeKind::Null => Some(String::from("null")),
        NodeKind::False => Some(String::from("false")),
        NodeKind::True => Some(String::from("true")),
        NodeKind::Int => Some(format!("{}", node.lo() as i64)),
        NodeKind::Uint => Some(format!("{}", node.lo())),
        NodeKind::Float => {
            let f = f64::from_bits(node.lo());
            Some(sanitize_preview(&format!("{f}"), max_bytes))
        }
        NodeKind::Number => {
            let raw = tape.raw_bytes(node)?;
            let s = core::str::from_utf8(raw).ok()?;
            Some(sanitize_preview(s, max_bytes))
        }
        NodeKind::Date32 => Some(format!("date({})", node.lo() as i32)),
        NodeKind::Timestamp64 => Some(format!("ts({})", node.lo() as i64)),
        NodeKind::Decimal64 => {
            let scale = (node.n() >> 8) as u8 as i8;
            Some(format!("dec({},scale={scale})", node.lo() as i64))
        }
        NodeKind::String => {
            let s = tape.decode_string_lossy(node, scratch);
            Some(format!(
                "\"{}\"",
                sanitize_preview(&s, max_bytes.saturating_sub(2))
            ))
        }
        NodeKind::Text | NodeKind::Attr => {
            let raw = tape.raw_bytes(node)?;
            let s = String::from_utf8_lossy(raw);
            Some(format!(
                "\"{}\"",
                sanitize_preview(&s, max_bytes.saturating_sub(2))
            ))
        }
        NodeKind::Bytes => {
            let len = tape.raw_bytes(node).map_or(0, <[u8]>::len);
            Some(format!("<{len} bytes>"))
        }
        NodeKind::Element | NodeKind::Object | NodeKind::Array | NodeKind::Document => None,
        NodeKind::Comment | NodeKind::Pi | NodeKind::Doctype => {
            let raw = tape.raw_bytes(node)?;
            let s = String::from_utf8_lossy(raw);
            Some(sanitize_preview(&s, max_bytes))
        }
    }
}

fn decode_key_text(tape: &TreeTape<'_>, node: Node, scratch: &mut Vec<u8>) -> String {
    match node.kind() {
        Some(NodeKind::String) => tape.decode_string_lossy(node, scratch),
        Some(NodeKind::Null) => String::from("null"),
        Some(NodeKind::True) => String::from("true"),
        Some(NodeKind::False) => String::from("false"),
        Some(NodeKind::Int) => format!("{}", node.lo() as i64),
        Some(NodeKind::Uint) => format!("{}", node.lo()),
        Some(NodeKind::Float) => format!("{}", f64::from_bits(node.lo())),
        _ => tape
            .raw_bytes(node)
            .map(|b| String::from_utf8_lossy(b).into_owned())
            .unwrap_or_default(),
    }
}

fn find_doc_root(tape: &TreeTape<'_>) -> Option<usize> {
    let nodes = tape.nodes();
    let root = *nodes.first()?;
    if root.kind() != Some(NodeKind::Document) {
        return Some(0);
    }
    match tape.doc_element_roots(0) {
        DocElemRoots::Single(el) => Some(el),
        DocElemRoots::Multi => Some(0),
        DocElemRoots::Empty => None,
    }
}

fn collect_document_children(
    tape: &TreeTape<'_>,
    doc_idx: usize,
    max_children: usize,
    max_preview_bytes: usize,
) -> (Vec<(String, usize)>, u64, Option<String>) {
    let nodes = tape.nodes();
    let end = doc_idx
        .saturating_add(nodes[doc_idx].n() as usize)
        .min(nodes.len());
    let max_scan = max_children.saturating_mul(2).max(64);
    let mut items = Vec::new();
    let mut omitted = 0u64;
    let mut scanned = 0usize;
    let mut text = String::new();
    let text_cap = max_preview_bytes.saturating_add(4);
    let mut cur = doc_idx + 1;
    while cur < end {
        if scanned >= max_scan {
            omitted = omitted.saturating_add(1);
            break;
        }
        scanned += 1;
        let cn = nodes[cur];
        match cn.kind() {
            Some(NodeKind::Element) => {
                if items.len() < max_children {
                    let tag = nodes
                        .get(cur + 1)
                        .and_then(|tn| tape.raw_bytes(*tn))
                        .map(|b| String::from_utf8_lossy(b).into_owned())
                        .unwrap_or_default();
                    items.push((tag, cur));
                } else {
                    omitted = omitted.saturating_add(1);
                }
                cur = tape.next_sibling(cur);
            }
            Some(NodeKind::Text) if !cn.is_ws_only() => {
                if text.len() < text_cap
                    && let Some(b) = tape.raw_bytes(cn)
                {
                    let rem = text_cap - text.len();
                    let mut take = b.len().min(rem.saturating_add(4));
                    while take > 0 && take < b.len() && (b[take] & 0xC0) == 0x80 {
                        take -= 1;
                    }
                    let decoded = String::from_utf8_lossy(&b[..take]);
                    text.push_str(&truncate_to_utf8_budget(&decoded, rem));
                }
                cur += 1;
            }
            Some(NodeKind::String)
                if cn.role() == Some(NodeRole::Key)
                    && cur + 1 < end
                    && nodes[cur + 1].kind() == Some(NodeKind::Pi) =>
            {
                cur += 2;
            }
            _ => cur = tape.next_sibling(cur),
        }
    }
    let text_opt = (!text.is_empty()).then_some(text);
    (items, omitted, text_opt)
}

fn collect_element_children(
    tape: &TreeTape<'_>,
    elem_idx: usize,
    max_children: usize,
    max_preview_bytes: usize,
    scratch: &mut Vec<u8>,
) -> (Vec<(String, usize)>, u64, Option<String>) {
    let nodes = tape.nodes();
    let end = elem_idx
        .saturating_add(nodes[elem_idx].n() as usize)
        .min(nodes.len());
    let max_scan = max_children.saturating_mul(2).max(64);
    let mut items = Vec::new();
    let mut omitted = 0u64;
    let mut scanned = 0usize;
    let mut text = String::new();
    let text_cap = max_preview_bytes.saturating_add(4);
    let mut cur = elem_idx + 2;
    while cur < end {
        if scanned >= max_scan {
            omitted = omitted.saturating_add(1);
            break;
        }
        scanned += 1;
        let cn = nodes[cur];
        match cn.kind() {
            Some(NodeKind::String) if cn.role() == Some(NodeRole::Key) => {
                if cur + 1 < end && nodes[cur + 1].kind() == Some(NodeKind::Attr) {
                    if items.len() < max_children {
                        let mut k = String::from("@");
                        k.push_str(&decode_key_text(tape, cn, scratch));
                        items.push((k, cur + 1));
                    } else {
                        omitted = omitted.saturating_add(1);
                    }
                }
                cur += 2;
            }
            Some(NodeKind::Element) => {
                if items.len() < max_children {
                    let tag = nodes
                        .get(cur + 1)
                        .and_then(|tn| tape.raw_bytes(*tn))
                        .map(|b| String::from_utf8_lossy(b).into_owned())
                        .unwrap_or_default();
                    items.push((tag, cur));
                } else {
                    omitted = omitted.saturating_add(1);
                }
                cur = tape.next_sibling(cur);
            }
            Some(NodeKind::Text) if !cn.is_ws_only() => {
                if text.len() < text_cap
                    && let Some(b) = tape.raw_bytes(cn)
                {
                    let rem = text_cap - text.len();
                    let mut take = b.len().min(rem.saturating_add(4));
                    while take > 0 && take < b.len() && (b[take] & 0xC0) == 0x80 {
                        take -= 1;
                    }
                    let decoded = String::from_utf8_lossy(&b[..take]);
                    text.push_str(&truncate_to_utf8_budget(&decoded, rem));
                }
                cur += 1;
            }
            _ => cur = tape.next_sibling(cur),
        }
    }
    let text_opt = (!text.is_empty()).then_some(text);
    (items, omitted, text_opt)
}

struct QueueItem {
    idx: usize,
    path: String,
    depth: usize,
}

/// Summarizes a single [`TreeTape`] using breadth-first budget-bounded traversal.
#[must_use]
pub fn outline_tape(format: &str, tape: &TreeTape<'_>, opts: &OutlineOptions) -> OutlineReport {
    let nodes = tape.nodes();
    let Some(root_idx) = find_doc_root(tape) else {
        return OutlineReport {
            format: String::from(format),
            kind: OutlineKind::Tree,
            byte_len: Some(tape.src().len() as u64),
            record_count: Some(0),
            record_count_partial: false,
            sampled_rows: None,
            root_type: Some(String::from("empty")),
            column_count: None,
            entries: Vec::new(),
            columns: Vec::new(),
            omitted: 0,
            truncated: false,
        };
    };
    let budget = opts.effective_budget_bytes();
    let max_entries = (budget / 12).clamp(16, 1024);
    let max_children_per_container = (budget / 16).clamp(8, 256);

    let root_node = nodes[root_idx];
    let root_kind = String::from(node_type_name(root_node));
    let mut entries = Vec::new();
    let mut queue = VecDeque::new();
    let mut scratch = Vec::new();
    let mut omitted = 0u64;
    let mut truncated = false;

    queue.push_back(QueueItem {
        idx: root_idx,
        path: root_path(opts.path_style),
        depth: 0,
    });

    while let Some(item) = queue.pop_front() {
        if entries.len() >= max_entries {
            omitted = omitted.saturating_add(1);
            truncated = true;
            break;
        }
        let node = nodes[item.idx];
        let vtype = String::from(node_type_name(node));
        let depth_allowed = opts.max_depth.is_none_or(|md| item.depth < md);

        match node.kind() {
            Some(NodeKind::Object) => {
                let total = tape
                    .container_len(item.idx as u32)
                    .map(u64::from)
                    .unwrap_or(0);
                let mut shown = 0u64;
                let mut entry_omitted = 0u64;
                if depth_allowed {
                    let end = item.idx.saturating_add(node.n() as usize).min(nodes.len());
                    let mut ki = item.idx + 1;
                    while ki < end {
                        let vi = tape.next_sibling(ki);
                        if vi >= end {
                            break;
                        }
                        if (shown as usize) >= max_children_per_container
                            || entries.len() + queue.len() + 1 >= max_entries
                        {
                            entry_omitted = total.saturating_sub(shown);
                            truncated = true;
                            break;
                        }
                        let key = decode_key_text(tape, nodes[ki], &mut scratch);
                        let child_path = join_key(&item.path, &key, opts.path_style);
                        queue.push_back(QueueItem {
                            idx: vi,
                            path: child_path,
                            depth: item.depth + 1,
                        });
                        shown += 1;
                        ki = tape.next_sibling(vi);
                    }
                    omitted = omitted.saturating_add(entry_omitted);
                } else if total > 0 {
                    entry_omitted = total;
                    omitted = omitted.saturating_add(total);
                    truncated = true;
                }
                entries.push(OutlineEntry {
                    path: item.path,
                    depth: item.depth,
                    value_type: vtype,
                    count: Some(total),
                    preview: None,
                    samples: Vec::new(),
                    omitted_children: entry_omitted,
                });
            }
            Some(NodeKind::Array) => {
                let total = tape
                    .container_len(item.idx as u32)
                    .map(u64::from)
                    .unwrap_or(0);
                let end = item.idx.saturating_add(node.n() as usize).min(nodes.len());
                let mut samples = Vec::new();
                let mut first_container: Option<(usize, usize)> = None;
                let mut ci = item.idx + 1;
                let mut scanned = 0usize;
                let sample_scan_cap = opts.sample_values.clamp(1, 8);
                while ci < end && scanned < sample_scan_cap {
                    let cn = nodes[ci];
                    if cn.is_container() {
                        if first_container.is_none() {
                            first_container = Some((scanned, ci));
                        }
                    } else if samples.len() < opts.sample_values
                        && let Some(pv) =
                            scalar_preview(tape, ci, opts.max_preview_bytes, &mut scratch)
                    {
                        samples.push(pv);
                    }
                    scanned += 1;
                    ci = tape.next_sibling(ci);
                }
                let mut entry_omitted = 0u64;
                if let Some((fc_idx, fc)) = first_container
                    && depth_allowed
                    && entries.len() + queue.len() + 1 < max_entries
                {
                    queue.push_back(QueueItem {
                        idx: fc,
                        path: join_index(&item.path, fc_idx, opts.path_style),
                        depth: item.depth + 1,
                    });
                    entry_omitted = total.saturating_sub(1);
                    if entry_omitted > 0 {
                        truncated = true;
                        omitted = omitted.saturating_add(entry_omitted);
                    }
                } else if total > samples.len() as u64 {
                    entry_omitted = total.saturating_sub(samples.len() as u64);
                    truncated = true;
                    omitted = omitted.saturating_add(entry_omitted);
                }
                entries.push(OutlineEntry {
                    path: item.path,
                    depth: item.depth,
                    value_type: vtype,
                    count: Some(total),
                    preview: None,
                    samples,
                    omitted_children: entry_omitted,
                });
            }
            Some(kind @ (NodeKind::Document | NodeKind::Element)) => {
                let (children, skipped_children, text) = if kind == NodeKind::Document {
                    collect_document_children(
                        tape,
                        item.idx,
                        max_children_per_container,
                        opts.max_preview_bytes,
                    )
                } else {
                    collect_element_children(
                        tape,
                        item.idx,
                        max_children_per_container,
                        opts.max_preview_bytes,
                        &mut scratch,
                    )
                };
                let total = (children.len() as u64).saturating_add(skipped_children);
                let mut entry_omitted = skipped_children;
                let preview = text.map(|t| {
                    format!(
                        "\"{}\"",
                        sanitize_preview(&t, opts.max_preview_bytes.saturating_sub(2))
                    )
                });
                if depth_allowed {
                    let mut seen_tags: BTreeMap<String, usize> = BTreeMap::new();
                    for (shown, (name, cidx)) in children.into_iter().enumerate() {
                        if entries.len() + queue.len() + 1 >= max_entries {
                            entry_omitted = total.saturating_sub(shown as u64);
                            truncated = true;
                            break;
                        }
                        let seen = seen_tags.entry(name.clone()).or_insert(0);
                        let mut cpath = join_key(&item.path, &name, opts.path_style);
                        if *seen > 0 {
                            cpath = join_index(&cpath, *seen, opts.path_style);
                        }
                        *seen += 1;
                        queue.push_back(QueueItem {
                            idx: cidx,
                            path: cpath,
                            depth: item.depth + 1,
                        });
                    }
                    if skipped_children > 0 {
                        truncated = true;
                    }
                    omitted = omitted.saturating_add(entry_omitted);
                } else if total > 0 {
                    entry_omitted = total;
                    omitted = omitted.saturating_add(total);
                    truncated = true;
                }
                let display_type = if kind == NodeKind::Element {
                    let tag_name = nodes
                        .get(item.idx + 1)
                        .and_then(|tn| tape.raw_bytes(*tn))
                        .map(|b| String::from_utf8_lossy(b).into_owned());
                    match tag_name {
                        Some(t) if !t.is_empty() => format!("element<{t}>"),
                        _ => vtype,
                    }
                } else {
                    vtype
                };
                entries.push(OutlineEntry {
                    path: item.path,
                    depth: item.depth,
                    value_type: display_type,
                    count: Some(total),
                    preview,
                    samples: Vec::new(),
                    omitted_children: entry_omitted,
                });
            }
            _ => {
                let preview = scalar_preview(tape, item.idx, opts.max_preview_bytes, &mut scratch);
                entries.push(OutlineEntry {
                    path: item.path,
                    depth: item.depth,
                    value_type: vtype,
                    count: None,
                    preview,
                    samples: Vec::new(),
                    omitted_children: 0,
                });
            }
        }
    }

    if !queue.is_empty() {
        omitted = omitted.saturating_add(queue.len() as u64);
        truncated = true;
    }

    OutlineReport {
        format: String::from(format),
        kind: OutlineKind::Tree,
        byte_len: Some(tape.src().len() as u64),
        record_count: Some(1),
        record_count_partial: false,
        sampled_rows: None,
        root_type: Some(root_kind),
        column_count: None,
        entries,
        columns: Vec::new(),
        omitted,
        truncated,
    }
}

/// Summarizes a slice of [`TreeTape`] documents (e.g. NDJSON or multi-doc YAML).
#[must_use]
pub fn outline_tapes(format: &str, tapes: &[TreeTape<'_>], opts: &OutlineOptions) -> OutlineReport {
    if tapes.len() == 1 {
        return outline_tape(format, &tapes[0], opts);
    }
    let mut merger = StreamMerger::new(opts);
    for t in tapes {
        merger.observe(t, opts);
    }
    merger.finish(format, tapes.len() as u64, false, opts)
}

#[derive(Default)]
struct FieldStat {
    types: Vec<&'static str>,
    count: u64,
    samples: Vec<String>,
}

pub(crate) struct StreamMerger {
    fields: BTreeMap<String, FieldStat>,
    omitted_keys: BTreeSet<String>,
    omitted_overflow: bool,
    root_types: Vec<&'static str>,
    max_fields: usize,
    scratch: Vec<u8>,
}

impl StreamMerger {
    pub(crate) fn new(opts: &OutlineOptions) -> Self {
        let max_fields = (opts.effective_budget_bytes() / 24).clamp(12, 256);
        Self {
            fields: BTreeMap::new(),
            omitted_keys: BTreeSet::new(),
            omitted_overflow: false,
            root_types: Vec::new(),
            max_fields,
            scratch: Vec::new(),
        }
    }

    pub(crate) fn observe(&mut self, tape: &TreeTape<'_>, opts: &OutlineOptions) {
        let nodes = tape.nodes();
        let Some(root_idx) = find_doc_root(tape) else {
            return;
        };
        let root = nodes[root_idx];
        let rt = node_type_name(root);
        if !self.root_types.contains(&rt) {
            self.root_types.push(rt);
        }
        if root.kind() != Some(NodeKind::Object) {
            return;
        }
        let end = root_idx.saturating_add(root.n() as usize).min(nodes.len());
        let mut ki = root_idx + 1;
        while ki < end {
            let vi = tape.next_sibling(ki);
            if vi >= end {
                break;
            }
            let kn = nodes[ki];
            let raw_key = if kn.kind() == Some(NodeKind::String)
                && (kn.flags() & crate::model::node_flags::NEEDS_DECODE) == 0
            {
                tape.raw_bytes(kn)
                    .and_then(|b| core::str::from_utf8(b).ok())
            } else {
                None
            };
            let existing = if let Some(rk) = raw_key {
                self.fields.get_mut(rk)
            } else {
                let decoded = decode_key_text(tape, kn, &mut self.scratch);
                if self.fields.contains_key(&decoded) {
                    self.fields.get_mut(&decoded)
                } else if self.fields.len() >= self.max_fields {
                    if self.omitted_keys.len() < self.max_fields {
                        self.omitted_keys.insert(decoded);
                    } else {
                        self.omitted_overflow = true;
                    }
                    ki = tape.next_sibling(vi);
                    continue;
                } else {
                    Some(self.fields.entry(decoded).or_default())
                }
            };
            let st = if let Some(s) = existing {
                s
            } else {
                let rk = raw_key.unwrap_or("");
                if self.fields.len() >= self.max_fields {
                    if self.omitted_keys.len() < self.max_fields {
                        if !self.omitted_keys.contains(rk) {
                            self.omitted_keys.insert(String::from(rk));
                        }
                    } else {
                        self.omitted_overflow = true;
                    }
                    ki = tape.next_sibling(vi);
                    continue;
                }
                self.fields.entry(String::from(rk)).or_default()
            };
            st.count += 1;
            let ty = node_type_name(nodes[vi]);
            if !st.types.contains(&ty) && st.types.len() < 4 {
                st.types.push(ty);
            }
            if st.samples.len() < opts.sample_values
                && let Some(pv) =
                    scalar_preview(tape, vi, opts.max_preview_bytes, &mut self.scratch)
                && !st.samples.contains(&pv)
            {
                st.samples.push(pv);
            }
            ki = tape.next_sibling(vi);
        }
    }

    pub(crate) fn finish(
        self,
        format: &str,
        doc_count: u64,
        truncated: bool,
        opts: &OutlineOptions,
    ) -> OutlineReport {
        let omitted_fields = self.omitted_keys.len() as u64;
        let root_type = if self.root_types.is_empty() {
            String::from("empty")
        } else {
            self.root_types.join("|")
        };
        let mut entries = Vec::with_capacity(self.fields.len() + 1);
        let root_p = root_path(opts.path_style);
        if !self.fields.is_empty() {
            entries.push(OutlineEntry {
                path: root_p.clone(),
                depth: 0,
                value_type: root_type.clone(),
                count: Some((self.fields.len() as u64) + omitted_fields),
                preview: None,
                samples: Vec::new(),
                omitted_children: omitted_fields,
            });
            for (k, st) in self.fields {
                entries.push(OutlineEntry {
                    path: join_key(&root_p, &k, opts.path_style),
                    depth: 1,
                    value_type: st.types.join("|"),
                    count: Some(st.count),
                    preview: None,
                    samples: st.samples,
                    omitted_children: 0,
                });
            }
        }
        OutlineReport {
            format: String::from(format),
            kind: OutlineKind::Stream,
            byte_len: None,
            record_count: Some(doc_count),
            record_count_partial: false,
            sampled_rows: None,
            root_type: Some(root_type),
            column_count: None,
            entries,
            columns: Vec::new(),
            omitted: omitted_fields,
            truncated: truncated || omitted_fields > 0 || self.omitted_overflow,
        }
    }
}
