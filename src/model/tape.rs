//! Preorder 16-byte [`Node`] and flat [`TreeTape`] document representation.

use alloc::sync::Arc;
use alloc::vec::Vec;
use core::mem::{align_of, offset_of, size_of};

use super::{
    NodeIdx, NodeKind, NodeRole, ParseErrorKind, SPAN_OFFSET_MASK, facts, hash_name16, node_flags,
    node_ns, pack_span_meta, unescape_json_string_append,
};

const ELEM_FLAG_HAS_ATTR_OR_NS: u8 = 1 << 0;
const ELEM_FLAG_IS_HTML_NS: u8 = 1 << 1;

/// Packs `(attr_count, ns_decl_count, ns_id, name_hash16)` into the 64-bit `lo` word of a
/// [`NodeKind::Element`] node (`w0 = attr_count | (ns_decl_count << 16)`,
/// `w1 = elem_flags | (ns_id << 8) | (name_hash16 << 16)`).
#[cfg(any(feature = "fmt-xml", feature = "fmt-markdown"))]
#[inline(always)]
pub(crate) const fn pack_element_lo(
    attr_count: u16,
    ns_decl_count: u16,
    ns_id: u8,
    name_hash16: u16,
) -> u64 {
    let mut elem_flags = 0u8;
    if attr_count > 0 || ns_decl_count > 0 {
        elem_flags |= ELEM_FLAG_HAS_ATTR_OR_NS;
    }
    if ns_id == node_ns::HTML {
        elem_flags |= ELEM_FLAG_IS_HTML_NS;
    }
    (attr_count as u64)
        | ((ns_decl_count as u64) << 16)
        | ((elem_flags as u64) << 32)
        | ((ns_id as u64) << 40)
        | ((name_hash16 as u64) << 48)
}

/// Overflow direct-child count for containers whose inline 15-bit count saturated.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C)]
pub(crate) struct ChildCount {
    pub(crate) node: NodeIdx,
    pub(crate) count: u32,
}

/// A 16-byte preorder tape node inside a [`TreeTape`].
///
/// Container nodes store their subtree width in [`Node::n`], so the next sibling after container
/// `i` is always at index `i + nodes[i].n() as usize`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(C, align(8))]
pub struct Node {
    // Raw `u8` tags keep FFI/ASM writes sound; `pub(crate)` fields prevent safe callers from
    // forging out-of-bounds spans or zero-width containers.
    pub(crate) lo: u64,
    pub(crate) n: u32,
    pub(crate) kind: u8,
    pub(crate) role: u8,
    pub(crate) flags: u16,
}

const _: () = {
    assert!(size_of::<Node>() == 16);
    assert!(align_of::<Node>() == 8);
    assert!(offset_of!(Node, lo) == 0);
    assert!(offset_of!(Node, n) == 8);
    assert!(offset_of!(Node, kind) == 12);
    assert!(offset_of!(Node, role) == 13);
    assert!(offset_of!(Node, flags) == 14);
};

impl Node {
    /// Constructs a raw 16-byte preorder tape node (crate-internal builder helper).
    #[allow(dead_code)]
    #[inline(always)]
    pub(crate) const fn new_raw(
        lo: u64,
        n: u32,
        kind: NodeKind,
        role: NodeRole,
        flags: u16,
    ) -> Self {
        Self {
            lo,
            n,
            kind: kind as u8,
            role: role as u8,
            flags,
        }
    }

    /// Byte offset, opening delimiter offset, or raw 64-bit inline typed payload.
    #[inline]
    #[must_use]
    pub const fn lo(self) -> u64 {
        self.lo
    }
    /// Byte length for scalars, subtree node count (`>= 1`) for containers, or inline type metadata.
    #[inline]
    #[must_use]
    pub const fn n(self) -> u32 {
        self.n
    }

    /// Returns `true` if this node is a non-span inline scalar key (`null`, `bool`, `int`,
    /// `uint`, `float`, `date`, `timestamp`, `decimal`) formatted by [`Self::format_typed_key`].
    #[inline]
    pub(crate) fn is_typed_key(self) -> bool {
        matches!(
            self.kind(),
            Some(
                NodeKind::Null
                    | NodeKind::True
                    | NodeKind::False
                    | NodeKind::Int
                    | NodeKind::Uint
                    | NodeKind::Float
                    | NodeKind::Date32
                    | NodeKind::Timestamp64
                    | NodeKind::Decimal64
            )
        )
    }

    #[inline]
    fn static_typed_key_bytes(self) -> Option<&'static [u8]> {
        match self.kind()? {
            NodeKind::Null => Some(b"null"),
            NodeKind::True => Some(b"true"),
            NodeKind::False => Some(b"false"),
            NodeKind::Float => {
                let f = f64::from_bits(self.lo());
                if f.is_nan() {
                    Some(b"NaN")
                } else if f.is_infinite() {
                    Some(if f.is_sign_negative() {
                        b"-Infinity"
                    } else {
                        b"Infinity"
                    })
                } else {
                    None
                }
            }
            _ => None,
        }
    }

    /// Formats a non-span inline scalar key (`null`, `bool`, `int`, `uint`, `float`, `date`,
    /// `timestamp`, `decimal`) into canonical key bytes matching [`TreeTape::decode_key_bytes`].
    #[inline]
    pub(crate) fn format_typed_key(self, buf: &mut Vec<u8>) -> &[u8] {
        if let Some(lit) = self.static_typed_key_bytes() {
            return lit;
        }
        buf.clear();
        if self.kind() == Some(NodeKind::Float) {
            super::write::write_f64_json_bytes(f64::from_bits(self.lo()), buf);
        } else if !super::write::write_tape_num_bool(self, true, buf) {
            super::write::write_tape_temporal(self, true, buf);
        }
        buf.as_slice()
    }

    /// Formats a non-span inline scalar key into a `Cow<'static, [u8]>`, avoiding heap allocation
    /// for static literals (`null`, `true`, `false`, `NaN`, `Infinity`, `-Infinity`).
    #[allow(dead_code)]
    #[inline]
    pub(crate) fn format_typed_key_cow(self) -> Option<alloc::borrow::Cow<'static, [u8]>> {
        use alloc::borrow::Cow;
        if let Some(lit) = self.static_typed_key_bytes() {
            return Some(Cow::Borrowed(lit));
        }
        if !self.is_typed_key() {
            return None;
        }
        let mut tmp = Vec::new();
        let _ = self.format_typed_key(&mut tmp);
        Some(Cow::Owned(tmp))
    }
    /// Scalar bitflags (see [`node_flags`]) or packed inline child count for containers.
    #[inline]
    #[must_use]
    pub const fn flags(self) -> u16 {
        self.flags
    }
    /// Returns the node's [`NodeKind`], or `None` if the raw tag is invalid.
    #[inline]
    #[must_use]
    pub const fn kind(self) -> Option<NodeKind> {
        NodeKind::from_u8(self.kind)
    }
    /// Returns the node's [`NodeRole`], or `None` if the raw tag is invalid.
    #[inline]
    #[must_use]
    pub const fn role(self) -> Option<NodeRole> {
        match self.role {
            0 => Some(NodeRole::Value),
            1 => Some(NodeRole::Key),
            _ => None,
        }
    }
    /// Returns `true` for container nodes (`Array`, `Object`, `Element`, `Document`).
    #[inline]
    #[must_use]
    pub const fn is_container(self) -> bool {
        matches!(self.kind(), Some(k) if k.is_container())
    }
    /// Returns the packed 16-bit screening name hash (`Element`/`Attr`/`String(Key)`), or `0`.
    #[inline]
    #[must_use]
    pub const fn name_hash16(self) -> u16 {
        if self.has_name_meta() {
            (self.lo >> 48) as u16
        } else {
            0
        }
    }
    /// Returns the packed 8-bit namespace ID (see [`node_ns`]) for markup/key nodes, or `0`.
    #[inline]
    #[must_use]
    pub const fn ns_id(self) -> u8 {
        if self.has_name_meta() {
            ((self.lo >> 40) & 0xFF) as u8
        } else {
            0
        }
    }
    #[inline]
    const fn has_name_meta(self) -> bool {
        self.kind == NodeKind::Element as u8
            || self.kind == NodeKind::Attr as u8
            || (self.kind == NodeKind::String as u8 && self.role == NodeRole::Key as u8)
    }
    /// Returns the packed attribute count for [`NodeKind::Element`] (saturating at `u16::MAX`).
    #[inline]
    #[must_use]
    pub const fn attr_count(self) -> u16 {
        if self.kind == NodeKind::Element as u8 {
            (self.lo & 0xFFFF) as u16
        } else {
            0
        }
    }
    /// Returns the packed namespace declaration count for [`NodeKind::Element`].
    #[inline]
    #[must_use]
    pub const fn ns_decl_count(self) -> u16 {
        if self.kind == NodeKind::Element as u8 {
            ((self.lo >> 16) & 0xFFFF) as u16
        } else {
            0
        }
    }
    /// Returns `true` when this [`NodeKind::Element`] carries attributes or namespace declarations.
    #[inline]
    #[must_use]
    pub const fn has_attr_or_ns(self) -> bool {
        self.kind == NodeKind::Element as u8
            && (((self.lo >> 32) as u8) & ELEM_FLAG_HAS_ATTR_OR_NS) != 0
    }
    /// Returns `true` when this markup node belongs to the HTML namespace.
    #[inline]
    #[must_use]
    pub const fn is_html_ns(self) -> bool {
        self.ns_id() == node_ns::HTML
            || if self.kind == NodeKind::Element as u8 {
                (((self.lo >> 32) as u8) & ELEM_FLAG_IS_HTML_NS) != 0
            } else {
                (self.flags & node_flags::IS_HTML_NS) != 0
            }
    }
    /// Returns `true` when this is a whitespace-only [`NodeKind::Text`] node.
    #[inline]
    #[must_use]
    pub const fn is_ws_only(self) -> bool {
        self.kind == NodeKind::Text as u8 && (self.flags & node_flags::IS_WS_ONLY) != 0
    }
    /// Unpacks `(ticks, unit_code, tz_id)` for a [`NodeKind::Timestamp64`] node.
    #[inline]
    #[must_use]
    pub(crate) const fn timestamp_parts(self) -> (i64, u8, u16) {
        (self.lo as i64, ((self.n >> 16) & 3) as u8, self.n as u16)
    }
    /// Unpacks the decimal scale (`i8`) for a [`NodeKind::Decimal64`] node.
    #[inline]
    #[must_use]
    pub(crate) const fn decimal_scale(self) -> i8 {
        ((self.n >> 8) & 0xFF) as i8
    }
}

/// Cardinality of direct content children under a [`NodeKind::Document`] node.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DocElemRoots {
    /// Document contains zero direct `Element` children and zero non-whitespace top-level `Text`
    /// nodes (empty, comment-only, or whitespace-only).
    Empty,
    /// Document contains exactly one direct `Element` child at preorder index `idx` and zero
    /// top-level non-whitespace `Text` nodes (standard XML 1.0 and full HTML5 documents).
    Single(usize),
    /// Document contains two or more direct `Element` children, OR top-level non-whitespace
    /// `Text` with zero or more `Element` children (e.g., raw-HTML-only Markdown docs or top-level
    /// raw HTML + single `<section>`), so top-level raw HTML is never silently dropped.
    Multi,
}

/// Flat, preorder-indexed parsed document borrowing the original input bytes.
///
/// Scalar values stay zero-copy slices into [`TreeTape::src`] unless decoding or format conversion
/// places bytes in [`TreeTape::arena`].
#[derive(Debug, Clone)]
pub struct TreeTape<'src> {
    src: &'src [u8],
    pub(super) nodes: Vec<Node>,
    // Owned byte slab for decoded/non-contiguous scalars (`node_flags::IN_ARENA`). Empty for JSON.
    pub(super) arena: Vec<u8>,
    // Sorted by `ChildCount::node`; populated only when a container reaches `CONTAINER_MAX_CHILDREN`.
    pub(super) counts: Vec<ChildCount>,
    // Sparse read-only XML namespace scope table; `None` (zero heap allocation) when unused.
    pub(super) ns_scopes: Option<Arc<facts::NamespaceTable>>,
    pub(super) root_close: u64,
}

impl<'src> TreeTape<'src> {
    /// Creates an empty tape referencing `src`.
    #[must_use]
    pub(crate) const fn new(src: &'src [u8]) -> Self {
        Self {
            src,
            nodes: Vec::new(),
            arena: Vec::new(),
            counts: Vec::new(),
            ns_scopes: None,
            root_close: 0,
        }
    }

    /// Wraps pre-built parallel tape components with zero copies.
    #[cfg_attr(not(feature = "fmt-json"), allow(dead_code))]
    #[inline]
    #[must_use]
    pub(crate) fn from_parallel_parts(
        src: &'src [u8],
        nodes: Vec<Node>,
        arena: Vec<u8>,
        counts: Vec<ChildCount>,
        root_close: u64,
    ) -> Self {
        Self {
            src,
            nodes,
            arena,
            counts,
            ns_scopes: None,
            root_close,
        }
    }

    super::ref_getters! {
        /// Returns the original source byte slice borrowed by this tape.
        fn src -> &'src [u8] = |s| s.src;
        /// Returns the auxiliary byte arena used for [`node_flags::IN_ARENA`] scalars.
        fn arena -> &[u8] = |s| &s.arena;
        /// Returns all preorder [`Node`] entries in this document.
        fn nodes -> &[Node] = |s| &s.nodes;
        /// Returns the byte offset immediately past the root value's closing byte.
        fn root_close -> u64 = |s| s.root_close;
        /// Returns the sparse read-only XML namespace scope table attached to this tape, if any.
        fn ns_scopes -> Option<&facts::NamespaceTable> = |s| s.ns_scopes.as_deref();
    }

    /// Classifies the direct content children of `doc_idx` in O(children), terminating immediately
    /// once [`DocElemRoots::Multi`] is determined.
    #[inline]
    #[must_use]
    pub fn doc_element_roots(&self, doc_idx: usize) -> DocElemRoots {
        let nodes = self.nodes();
        let Some(&doc) = nodes.get(doc_idx) else {
            return DocElemRoots::Empty;
        };
        if doc.kind() != Some(NodeKind::Document) {
            return DocElemRoots::Empty;
        }
        let end = doc_idx.saturating_add(doc.n() as usize).min(nodes.len());
        let mut cur = doc_idx + 1;
        let mut first: Option<usize> = None;
        while cur < end {
            let n = nodes[cur];
            if n.kind() == Some(NodeKind::Element) {
                if first.is_some() {
                    return DocElemRoots::Multi;
                }
                first = Some(cur);
                cur = self.next_sibling(cur);
            } else if n.kind() == Some(NodeKind::Text) && !n.is_ws_only() {
                return DocElemRoots::Multi;
            } else if n.kind() == Some(NodeKind::String)
                && n.role() == Some(NodeRole::Key)
                && cur + 1 < end
                && nodes[cur + 1].kind() == Some(NodeKind::Pi)
            {
                cur += 2;
            } else {
                cur = self.next_sibling(cur);
            }
        }
        first.map_or(DocElemRoots::Empty, DocElemRoots::Single)
    }

    /// Detaches this tape from its borrowed source slice by relocating any source-backed
    /// scalar spans into [`Self::arena`], preserving all node metadata, flags, and hashes.
    #[allow(dead_code)]
    #[must_use]
    pub(crate) fn into_owned(mut self) -> TreeTape<'static> {
        if !self.src.is_empty() {
            for node in &mut self.nodes {
                if (node.flags & node_flags::IN_ARENA) != 0 {
                    continue;
                }
                let Some(kind) = node.kind() else {
                    continue;
                };
                if kind.is_container() || kind.is_inline_typed() {
                    continue;
                }
                let start = (node.lo & SPAN_OFFSET_MASK) as usize;
                let len = node.n as usize;
                let new_off = if len == 0 {
                    0u64
                } else if let Some(bytes) = start
                    .checked_add(len)
                    .and_then(|end| self.src.get(start..end))
                {
                    let off = self.arena.len() as u64;
                    self.arena.extend_from_slice(bytes);
                    off
                } else {
                    node.n = 0;
                    0u64
                };
                node.lo = pack_span_meta(new_off, node.ns_id(), node.name_hash16());
                node.flags |= node_flags::IN_ARENA;
            }
        }
        TreeTape {
            src: &[],
            nodes: self.nodes,
            arena: self.arena,
            counts: self.counts,
            ns_scopes: self.ns_scopes,
            root_close: self.root_close,
        }
    }

    /// Collects direct attribute pairs `(key_idx, attr_idx)`, grouped child `Element` indices,
    /// direct `Text` node indices, and whether any `Comment` child was encountered under `idx`
    /// (`Document` when `is_doc`, `Element` otherwise).
    pub(crate) fn collect_markup_entries<'a>(
        &'a self,
        idx: usize,
        is_doc: bool,
        fallback_tag: Option<&'a [u8]>,
    ) -> MarkupEntries<'a> {
        let nodes = self.nodes();
        let Some(&parent) = nodes.get(idx) else {
            return MarkupEntries::default();
        };
        let end = idx.saturating_add(parent.n() as usize).min(nodes.len());
        let mut attrs = Vec::new();
        let mut children: TagGroups<&'a [u8]> = TagGroups::new();
        let mut text_nodes = Vec::new();
        let mut has_comment = false;
        let mut cur = idx + if is_doc { 1 } else { 2 };
        while cur < end {
            let cn = nodes[cur];
            match cn.kind() {
                Some(NodeKind::String)
                    if cur + 1 < end
                        && matches!(nodes[cur + 1].kind(), Some(NodeKind::Attr | NodeKind::Pi)) =>
                {
                    if !is_doc && nodes[cur + 1].kind() == Some(NodeKind::Attr) {
                        attrs.push((cur, cur + 1));
                    }
                    cur += 2;
                }
                Some(NodeKind::Element) => {
                    if let Some(tag) = nodes
                        .get(cur + 1)
                        .and_then(|tn| self.raw_bytes(*tn))
                        .or(fallback_tag)
                    {
                        children.push(tag, cur);
                    }
                    cur = self.next_sibling(cur);
                }
                Some(NodeKind::Text) => {
                    text_nodes.push(cur);
                    cur += 1;
                }
                Some(NodeKind::Comment) => {
                    has_comment = true;
                    cur += 1;
                }
                _ => cur = self.next_sibling(cur),
            }
        }
        MarkupEntries {
            attrs,
            children: children.into_vec(),
            text_nodes,
            has_comment,
        }
    }

    /// Projects a markup `Document` (`is_doc = true`) or `Element` (`is_doc = false`) into either
    /// `Err(leaf_text)` (when it has neither attributes nor child elements) or `Ok(fields)`
    /// containing `@attr`, optional `#text`, and grouped child-element [`MarkupField`]s, paired
    /// with whether any `Comment` child was seen.
    pub(crate) fn collect_markup_fields<'a>(
        &'a self,
        idx: usize,
        is_doc: bool,
        fallback_tag: Option<&'a [u8]>,
        strip_ws_leaf: bool,
        sort_children: bool,
    ) -> (Result<Vec<MarkupField<'a>>, Vec<u8>>, bool) {
        // Zero-allocation fast path for simple leaf elements (`<tag/>` or `<tag>text</tag>`).
        if !is_doc && let Some(&parent) = self.nodes.get(idx) {
            let span = parent.n() as usize;
            if span == 2 {
                return (Err(Vec::new()), false);
            }
            if span == 3
                && let Some(&tn) = self.nodes.get(idx + 2)
                && tn.kind() == Some(NodeKind::Text)
            {
                let text = if strip_ws_leaf && tn.is_ws_only() {
                    Vec::new()
                } else {
                    self.raw_bytes(tn).unwrap_or(&[]).to_vec()
                };
                return (Err(text), false);
            }
        }
        let m = self.collect_markup_entries(idx, is_doc, fallback_tag);
        let is_leaf = m.attrs.is_empty() && m.children.is_empty();
        let need_all = !is_doc && !strip_ws_leaf && is_leaf;
        let mut text = Vec::new();
        for ti in m.text_nodes {
            let n = self.nodes[ti];
            if (need_all || !n.is_ws_only())
                && let Some(raw) = self.raw_bytes(n)
            {
                text.extend_from_slice(raw);
            }
        }
        if is_leaf {
            return (Err(text), m.has_comment);
        }
        let non_ws_text = text;
        let mut children = m.children;
        if sort_children {
            children.sort_by(|a, b| a.0.cmp(b.0));
        }
        let mut fields = Vec::with_capacity(
            m.attrs.len() + usize::from(!non_ws_text.is_empty()) + children.len(),
        );
        let mut buf = Vec::new();
        for (ki, vi) in m.attrs {
            fields.push(MarkupField::Attr {
                key: alloc::format!("@{}", self.decode_string_lossy(self.nodes[ki], &mut buf)),
                val_idx: vi,
                raw: self.raw_bytes(self.nodes[vi]).unwrap_or(&[]),
            });
        }
        if !non_ws_text.is_empty() {
            fields.push(MarkupField::Text(non_ws_text));
        }
        for (tag, list) in children {
            fields.push(if list.len() == 1 {
                MarkupField::Child(tag, list[0])
            } else {
                MarkupField::Children(tag, list)
            });
        }
        (Ok(fields), m.has_comment)
    }

    /// Collects direct `Element` children of a multi-root `Document` (grouped in first-seen tag
    /// order using [`TagGroups`]) and direct non-whitespace `Text` node indices, skipping
    /// processing-instruction `(Key, Pi)` pairs safely within `doc_idx`'s bounds.
    #[allow(dead_code)]
    pub(crate) fn collect_doc_multi_children(
        &self,
        doc_idx: usize,
    ) -> (TagGroupList<'_>, Vec<usize>) {
        if self
            .nodes
            .get(doc_idx)
            .is_none_or(|n| n.kind() != Some(NodeKind::Document))
        {
            return (Vec::new(), Vec::new());
        }
        let m = self.collect_markup_entries(doc_idx, true, Some(&[]));
        let text_nodes = m
            .text_nodes
            .into_iter()
            .filter(|&ti| !self.nodes[ti].is_ws_only())
            .collect();
        (m.children, text_nodes)
    }

    /// Returns the index immediately past the subtree rooted at `idx` (`idx + n` for containers,
    /// `idx + 1` for scalars).
    #[inline]
    #[must_use]
    pub fn next_sibling(&self, idx: usize) -> usize {
        match self.nodes.get(idx).copied() {
            Some(node) if node.is_container() => idx.saturating_add((node.n() as usize).max(1)),
            _ => idx.saturating_add(1),
        }
    }

    /// Returns the direct child count of a container node (element count for arrays, member count
    /// for objects), or `None` if `idx` is out of bounds or not a container.
    #[inline]
    #[must_use]
    pub fn container_len(&self, idx: NodeIdx) -> Option<u32> {
        let node = *self.nodes.get(idx as usize)?;
        if !node.is_container() {
            return None;
        }
        let inline = node.flags & node_flags::CONTAINER_MAX_CHILDREN;
        if inline < node_flags::CONTAINER_MAX_CHILDREN {
            return Some(u32::from(inline));
        }
        self.counts
            .binary_search_by_key(&idx, |c| c.node)
            .ok()
            .map(|pos| self.counts[pos].count)
    }

    /// Returns the tape index of the first content child (after the tag QName and all attribute
    /// pairs) of [`NodeKind::Element`] at `elem_idx`, or the element's exclusive end index when
    /// it has no content children.
    ///
    /// Runs in O(1) (`elem_idx + 2 + 2 * attr_count`) whenever `attr_count < u16::MAX`, falling
    /// back to a linear attribute scan only if saturated or unpopulated.
    #[inline]
    #[must_use]
    pub fn first_content(&self, elem_idx: NodeIdx) -> usize {
        let i = elem_idx as usize;
        let Some(&elem) = self.nodes.get(i) else {
            return self.nodes.len();
        };
        if elem.kind() != Some(NodeKind::Element) {
            return (i + 1).min(self.nodes.len());
        }
        let end = i.saturating_add(elem.n() as usize).min(self.nodes.len());
        let attr_count = elem.attr_count();
        let mut cur = i
            .saturating_add(2)
            .saturating_add(2 * usize::from(attr_count))
            .min(end);
        while cur + 1 < end
            && self.nodes[cur].role() == Some(NodeRole::Key)
            && self.nodes[cur + 1].kind() == Some(NodeKind::Attr)
        {
            cur += 2;
        }
        cur
    }

    /// Returns `true` when `arr_idx` is a [`NodeKind::Array`] whose direct children each occupy
    /// exactly one tape slot (`node.n() - 1 == len`, satisfied by scalars as well as empty nested
    /// containers such as `[]` or `{}`), enabling O(1) random element indexing `arr_idx + 1 + k`.
    #[inline]
    #[must_use]
    pub fn is_all_scalar_array(&self, arr_idx: NodeIdx) -> bool {
        let Some(&node) = self.nodes.get(arr_idx as usize) else {
            return false;
        };
        if node.kind() != Some(NodeKind::Array) {
            return false;
        }
        self.container_len(arr_idx)
            .is_some_and(|len| node.n().saturating_sub(1) == len)
    }

    /// Lazily populates [`Node::name_hash16`] on unhashed [`NodeRole::Key`] string nodes whose
    /// bytes do not require escape decoding, enabling SIMD header screening without adding
    /// per-key hashing cost to raw JSON tape builds.
    pub fn ensure_key_hashes(&mut self) {
        let src = self.src;
        let arena = self.arena.as_slice();
        for node in &mut self.nodes {
            if node.role != NodeRole::Key as u8
                || node.kind != NodeKind::String as u8
                || (node.flags & node_flags::NEEDS_DECODE) != 0
                || node.name_hash16() != 0
            {
                continue;
            }
            let off = node.lo & SPAN_OFFSET_MASK;
            let start = off as usize;
            let end = start.saturating_add(node.n as usize);
            let buf = if (node.flags & node_flags::IN_ARENA) != 0 {
                arena
            } else {
                src
            };
            if let Some(raw) = buf.get(start..end) {
                node.lo = pack_span_meta(off, node.ns_id(), hash_name16(raw));
            }
        }
    }

    #[inline(always)]
    fn span_range(&self, node: Node, allow_arena: bool) -> Option<(bool, usize, usize)> {
        let in_arena = (node.flags & node_flags::IN_ARENA) != 0;
        if in_arena && !allow_arena {
            return None;
        }
        let kind = node.kind()?;
        if kind.is_container() || kind.is_inline_typed() {
            return None;
        }
        let start = usize::try_from(node.lo & SPAN_OFFSET_MASK).ok()?;
        let len = usize::try_from(node.n).ok()?;
        let end = start.checked_add(len)?;
        Some((in_arena, start, end))
    }

    /// Returns the raw byte slice for a span-backed scalar (from [`src`](Self::src) or
    /// [`arena`](Self::arena)), or `None` for containers, inline typed scalars, or invalid spans.
    #[inline]
    #[must_use]
    pub fn raw_bytes(&self, node: Node) -> Option<&[u8]> {
        let (in_arena, start, end) = self.span_range(node, true)?;
        if in_arena {
            self.arena.get(start..end)
        } else {
            self.src.get(start..end)
        }
    }

    /// Returns a zero-copy slice borrowing [`src`](Self::src) for source-backed scalars, or `None`
    /// if the node is arena-backed, a container, an inline typed scalar, or out of bounds.
    #[inline]
    #[must_use]
    pub fn src_bytes(&self, node: Node) -> Option<&'src [u8]> {
        let (_, start, end) = self.span_range(node, false)?;
        self.src.get(start..end)
    }

    /// Decodes a [`NodeKind::String`] node into `out` (clearing `out` first).
    ///
    /// Copies raw UTF-8 directly when [`node_flags::NEEDS_DECODE`] is unset, or unescapes RFC 8259
    /// escape sequences otherwise. Returns `None` if `node` is not a valid string node, or
    /// `Some(Err(kind))` on allocation or escape decoding failure.
    pub fn decode_string(
        &self,
        node: Node,
        out: &mut Vec<u8>,
    ) -> Option<Result<(), ParseErrorKind>> {
        if node.kind()? != NodeKind::String {
            return None;
        }
        let raw = self.raw_bytes(node)?;
        out.clear();
        if (node.flags & node_flags::NEEDS_DECODE) == 0 {
            if out.try_reserve(raw.len()).is_err() {
                return Some(Err(ParseErrorKind::OutOfMemory));
            }
            out.extend_from_slice(raw);
            return Some(Ok(()));
        }
        Some(unescape_json_string_append(raw, out))
    }

    /// Decodes a string or span node into an owned UTF-8 [`alloc::string::String`] using `buf` as
    /// reusable scratch space.
    #[must_use]
    pub fn decode_string_lossy(&self, node: Node, buf: &mut Vec<u8>) -> alloc::string::String {
        if matches!(self.decode_string(node, buf), Some(Ok(()))) {
            alloc::string::String::from_utf8_lossy(buf).into_owned()
        } else {
            self.raw_bytes(node)
                .map(|b| alloc::string::String::from_utf8_lossy(b).into_owned())
                .unwrap_or_default()
        }
    }

    /// Decodes a string-like or inline temporal/decimal node (`String`, `Text`, `Attr`, `Date32`,
    /// `Timestamp64`, `Decimal64`) into a zero-copy or owned UTF-8 [`alloc::borrow::Cow`].
    #[allow(dead_code)]
    pub(crate) fn decode_str_cow(
        &self,
        node: Node,
    ) -> Result<alloc::borrow::Cow<'_, str>, &'static str> {
        use alloc::borrow::Cow;
        match node.kind() {
            Some(NodeKind::String | NodeKind::Text | NodeKind::Attr)
                if (node.flags & node_flags::NEEDS_DECODE) == 0 =>
            {
                core::str::from_utf8(self.raw_bytes(node).ok_or("bad string span")?)
                    .map(Cow::Borrowed)
                    .map_err(|_| "invalid UTF-8")
            }
            Some(NodeKind::String | NodeKind::Text | NodeKind::Attr) => {
                let mut out = Vec::new();
                self.decode_string(node, &mut out)
                    .ok_or("bad string span")?
                    .map_err(ParseErrorKind::as_str)?;
                alloc::string::String::from_utf8(out)
                    .map(Cow::Owned)
                    .map_err(|_| "invalid UTF-8")
            }
            Some(NodeKind::Date32 | NodeKind::Timestamp64 | NodeKind::Decimal64) => {
                Ok(Cow::Owned(super::write::format_tape_date_ts_dec(node)))
            }
            _ => Err("expected string node in tape"),
        }
    }

    /// Decodes any mapping key node (string, number, or inline typed scalar such as `null`,
    /// `bool`, `int`, `float` including `NaN`/`Infinity`/`-Infinity`) into canonical UTF-8 key
    /// bytes matching [`super::write`].
    #[inline]
    pub fn decode_key_bytes<'a>(&'a self, kn: Node, buf: &'a mut Vec<u8>) -> &'a [u8] {
        if kn.kind() == Some(NodeKind::String) {
            if (kn.flags & node_flags::NEEDS_DECODE) == 0 {
                return self.raw_bytes(kn).unwrap_or(&[]);
            }
            return if matches!(self.decode_string(kn, buf), Some(Ok(()))) {
                buf.as_slice()
            } else {
                &[]
            };
        }
        if kn.is_typed_key() {
            return kn.format_typed_key(buf);
        }
        self.raw_bytes(kn).unwrap_or(&[])
    }

    /// Materializes the subtree rooted at `idx` as an owned [`super::columnar::ScalarValue`].
    #[cfg(feature = "__columnar")]
    #[must_use]
    pub fn to_scalar(&self, idx: usize) -> super::columnar::ScalarValue {
        self.to_scalar_depth(idx, 0)
    }

    #[cfg(feature = "__columnar")]
    fn to_scalar_depth(&self, idx: usize, depth: usize) -> super::columnar::ScalarValue {
        use super::columnar::ScalarValue;
        use alloc::string::String;

        const MAX_SCALAR_DEPTH: usize = 1024;
        if depth >= MAX_SCALAR_DEPTH {
            return ScalarValue::Null;
        }
        let Some(&n) = self.nodes.get(idx) else {
            return ScalarValue::Null;
        };
        let mut buf = Vec::new();
        match n.kind() {
            Some(NodeKind::Null) => ScalarValue::Null,
            Some(NodeKind::False) => ScalarValue::Bool(false),
            Some(NodeKind::True) => ScalarValue::Bool(true),
            Some(NodeKind::Int) => ScalarValue::Int64(n.lo() as i64),
            Some(NodeKind::Uint) => ScalarValue::UInt64(n.lo()),
            Some(NodeKind::Float) => ScalarValue::Float64(f64::from_bits(n.lo())),
            Some(NodeKind::Number) => self
                .raw_bytes(n)
                .and_then(|b| core::str::from_utf8(b).ok())
                .and_then(|s| {
                    s.parse::<i64>()
                        .ok()
                        .map(ScalarValue::Int64)
                        .or_else(|| s.parse::<u64>().ok().map(ScalarValue::UInt64))
                        .or_else(|| {
                            (s.trim_start_matches('-').len() <= 38)
                                .then(|| s.parse::<i128>().ok())
                                .flatten()
                                .map(|value| ScalarValue::Decimal128 {
                                    value,
                                    precision: 38,
                                    scale: 0,
                                })
                        })
                        .or_else(|| s.parse::<f64>().ok().map(ScalarValue::Float64))
                })
                .unwrap_or(ScalarValue::Null),
            Some(NodeKind::String) => ScalarValue::Utf8(self.decode_string_lossy(n, &mut buf)),
            Some(NodeKind::Bytes) => ScalarValue::Binary(self.raw_bytes(n).unwrap_or(&[]).to_vec()),
            Some(NodeKind::Date32) => ScalarValue::Date32(n.lo() as i32),
            Some(NodeKind::Timestamp64) => {
                let (ticks, unit_code, tz_id) = n.timestamp_parts();
                let unit = match unit_code {
                    0 => super::columnar::TimeUnit::Second,
                    1 => super::columnar::TimeUnit::Millisecond,
                    2 => super::columnar::TimeUnit::Microsecond,
                    _ => super::columnar::TimeUnit::Nanosecond,
                };
                ScalarValue::Timestamp64 { ticks, unit, tz_id }
            }
            Some(NodeKind::Decimal64) => ScalarValue::Decimal128 {
                value: i128::from(n.lo() as i64),
                precision: n.n() as u8,
                scale: n.decimal_scale(),
            },
            Some(NodeKind::Array) => {
                let end = idx.saturating_add(n.n() as usize).min(self.nodes.len());
                let (mut items, mut ci) = (Vec::new(), idx + 1);
                while ci < end {
                    items.push(self.to_scalar_depth(ci, depth + 1));
                    ci = self.next_sibling(ci);
                }
                ScalarValue::List(items)
            }
            Some(NodeKind::Object) => {
                let end = idx.saturating_add(n.n() as usize).min(self.nodes.len());
                let (mut fields, mut ki) = (Vec::new(), idx + 1);
                while ki < end {
                    let kb = self.decode_key_bytes(self.nodes[ki], &mut buf);
                    let k = String::from_utf8_lossy(kb).into_owned().into_boxed_str();
                    let vi = self.next_sibling(ki);
                    if vi >= end {
                        break;
                    }
                    fields.push((k, self.to_scalar_depth(vi, depth + 1)));
                    ki = self.next_sibling(vi);
                }
                ScalarValue::Struct(fields)
            }
            Some(NodeKind::Text | NodeKind::Attr) => ScalarValue::Utf8(
                self.raw_bytes(n)
                    .map(|b| String::from_utf8_lossy(b).into_owned())
                    .unwrap_or_default(),
            ),
            Some(NodeKind::Document) => match self.doc_element_roots(idx) {
                DocElemRoots::Single(el) => self.to_scalar_depth(el, depth + 1),
                DocElemRoots::Empty => ScalarValue::Null,
                DocElemRoots::Multi => self.markup_to_scalar(idx, true, depth),
            },
            Some(NodeKind::Element) => self.markup_to_scalar(idx, false, depth),
            _ => ScalarValue::Null,
        }
    }

    #[cfg(feature = "__columnar")]
    fn markup_to_scalar(
        &self,
        idx: usize,
        is_doc: bool,
        depth: usize,
    ) -> super::columnar::ScalarValue {
        use super::columnar::ScalarValue;
        use alloc::boxed::Box;
        use alloc::string::String;

        match self
            .collect_markup_fields(idx, is_doc, Some(&[]), false, false)
            .0
        {
            Err(t) => ScalarValue::Utf8(String::from_utf8_lossy(&t).into_owned()),
            Ok(fields) => ScalarValue::Struct(
                fields
                    .into_iter()
                    .map(|f| match f {
                        MarkupField::Attr { key, raw, .. } => (
                            key.into_boxed_str(),
                            ScalarValue::Utf8(String::from_utf8_lossy(raw).into_owned()),
                        ),
                        MarkupField::Text(t) => (
                            Box::from("#text"),
                            ScalarValue::Utf8(String::from_utf8_lossy(&t).into_owned()),
                        ),
                        MarkupField::Child(tag, ci) => (
                            String::from_utf8_lossy(tag).into_owned().into_boxed_str(),
                            self.to_scalar_depth(ci, depth + 1),
                        ),
                        MarkupField::Children(tag, ls) => (
                            String::from_utf8_lossy(tag).into_owned().into_boxed_str(),
                            ScalarValue::List(
                                ls.into_iter()
                                    .map(|ci| self.to_scalar_depth(ci, depth + 1))
                                    .collect(),
                            ),
                        ),
                    })
                    .collect(),
            ),
        }
    }
}

/// Single projected field of a markup `Document` or `Element` node produced by
/// [`TreeTape::collect_markup_fields`].
#[allow(dead_code)]
pub(crate) enum MarkupField<'a> {
    /// Attribute (`@name` key string, value node index, raw value bytes).
    Attr {
        key: alloc::string::String,
        val_idx: usize,
        raw: &'a [u8],
    },
    /// Non-whitespace `#text` content bytes.
    Text(Vec<u8>),
    /// Single child element (`tag`, `node_idx`).
    Child(&'a [u8], usize),
    /// Repeated child elements (`tag`, `node_indices` with `len >= 2`).
    Children(&'a [u8], Vec<usize>),
}

/// Direct children collected from a markup `Document` or `Element` node by
/// [`TreeTape::collect_markup_entries`].
#[derive(Debug, Default)]
pub(crate) struct MarkupEntries<'a> {
    pub(crate) attrs: Vec<(usize, usize)>,
    pub(crate) children: TagGroupList<'a>,
    pub(crate) text_nodes: Vec<usize>,
    #[allow(dead_code)]
    pub(crate) has_comment: bool,
}

/// Insertion-ordered tag-to-node-index groups (`(raw_tag_bytes, element_node_indices)`).
pub(crate) type TagGroupList<'a> = Vec<(&'a [u8], Vec<usize>)>;

/// Insertion-ordered tag-to-node-index grouping with a zero-allocation linear fast path for
/// `<= 16` distinct keys and automatic `BTreeMap` indexing above that threshold to avoid `O(K^2)`
/// scans on wide multi-root documents or elements.
#[derive(Debug, Default)]
pub(crate) struct TagGroups<K> {
    groups: Vec<(K, Vec<usize>)>,
    index: Option<alloc::collections::BTreeMap<K, usize>>,
}

impl<K: Ord + Copy> TagGroups<K> {
    const INDEX_THRESHOLD: usize = 16;

    #[inline]
    pub(crate) const fn new() -> Self {
        Self {
            groups: Vec::new(),
            index: None,
        }
    }

    #[inline]
    pub(crate) fn push(&mut self, tag: K, node_idx: usize) {
        if let Some(map) = self.index.as_mut() {
            if let Some(&pos) = map.get(&tag) {
                self.groups[pos].1.push(node_idx);
            } else {
                let pos = self.groups.len();
                self.groups.push((tag, alloc::vec![node_idx]));
                map.insert(tag, pos);
            }
        } else if let Some((_, list)) = self.groups.iter_mut().find(|(t, _)| *t == tag) {
            list.push(node_idx);
        } else {
            self.groups.push((tag, alloc::vec![node_idx]));
            if self.groups.len() == Self::INDEX_THRESHOLD {
                let mut map = alloc::collections::BTreeMap::new();
                for (i, (t, _)) in self.groups.iter().enumerate() {
                    map.insert(*t, i);
                }
                self.index = Some(map);
            }
        }
    }

    #[inline]
    #[allow(dead_code)]
    pub(crate) fn len(&self) -> usize {
        self.groups.len()
    }

    #[inline]
    pub(crate) fn into_vec(self) -> Vec<(K, Vec<usize>)> {
        self.groups
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{DemandSink, TapeSink};
    use alloc::format;
    use alloc::string::String;

    #[test]
    fn doc_element_roots_returns_empty_for_non_document() {
        let mut sink = TapeSink::new(b"hello");
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value);
        (regs, _) = sink.on_scalar(regs, 0, 5, NodeKind::String, NodeRole::Value, 0);
        (regs, _) = sink.on_close(regs, 5, NodeKind::Array);
        sink.finish_regs(regs);
        let tape = sink.finish(5).unwrap();
        assert_eq!(tape.doc_element_roots(0), DocElemRoots::Empty);
        assert_eq!(tape.doc_element_roots(1), DocElemRoots::Empty);
        assert_eq!(tape.doc_element_roots(99), DocElemRoots::Empty);
    }

    #[test]
    fn tag_groups_preserves_order_across_btree_upgrade() {
        let names: Vec<String> = (0..40).map(|i| format!("tag_{i:02}")).collect();
        let mut groups: TagGroups<&[u8]> = TagGroups::new();
        for (i, name) in names.iter().enumerate() {
            groups.push(name.as_bytes(), i);
        }
        // Interleave duplicates across both pre-upgrade and post-upgrade keys.
        for (i, name) in names.iter().enumerate().step_by(3) {
            groups.push(name.as_bytes(), 100 + i);
        }
        let out = groups.into_vec();
        assert_eq!(out.len(), 40);
        for (i, (tag, idxs)) in out.iter().enumerate() {
            assert_eq!(*tag, names[i].as_bytes());
            if i % 3 == 0 {
                assert_eq!(idxs, &[i, 100 + i]);
            } else {
                assert_eq!(idxs, &[i]);
            }
        }
    }

    #[cfg(feature = "__columnar")]
    #[test]
    fn to_scalar_unpacks_typed_scalars_and_bytes() {
        use super::super::columnar::{ScalarValue, TimeUnit};

        let mut sink = TapeSink::new(&[]);
        let mut regs = sink.init_regs();
        (regs, _) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value);
        (regs, _) = sink.on_typed_scalar(
            regs,
            (-5i64) as u64,
            0,
            NodeKind::Date32,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_typed_scalar(
            regs,
            1_700_000_000_123u64,
            (1u32 << 16) | 7, // Millisecond, tz_id=7
            NodeKind::Timestamp64,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_typed_scalar(
            regs,
            (-12345i64) as u64,
            (2u32 << 8) | 10, // precision=10, scale=2
            NodeKind::Decimal64,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_scalar_bytes(
            regs,
            b"\xDE\xAD\xBE\xEF",
            NodeKind::Bytes,
            NodeRole::Value,
            0,
        );
        (regs, _) = sink.on_close(regs, 0, NodeKind::Array);
        sink.finish_regs(regs);
        let tape = sink.finish(0).unwrap();

        assert_eq!(
            tape.to_scalar(0),
            ScalarValue::List(alloc::vec![
                ScalarValue::Date32(-5),
                ScalarValue::Timestamp64 {
                    ticks: 1_700_000_000_123,
                    unit: TimeUnit::Millisecond,
                    tz_id: 7,
                },
                ScalarValue::Decimal128 {
                    value: -12345,
                    precision: 10,
                    scale: 2,
                },
                ScalarValue::Binary(alloc::vec![0xDE, 0xAD, 0xBE, 0xEF]),
            ])
        );
    }

    #[test]
    fn into_owned_detaches_borrowed_spans_and_preserves_empty_spans() {
        let owned: TreeTape<'static> = {
            let local = alloc::vec![b'a', b'b', b'c', b'd'];
            let mut sink = crate::model::TapeSink::new(&local);
            let mut regs = sink.init_regs();
            (regs, _) = sink.on_open(regs, 0, NodeKind::Array, NodeRole::Value);
            (regs, _) = sink.on_scalar(regs, 1, 2, NodeKind::String, NodeRole::Value, 0);
            (regs, _) = sink.on_scalar(regs, 3, 0, NodeKind::String, NodeRole::Value, 0);
            (regs, _) = sink.on_close(regs, 4, NodeKind::Array);
            sink.finish_regs(regs);
            sink.finish(4).unwrap().into_owned()
        };
        assert_eq!(owned.raw_bytes(owned.nodes()[1]), Some(b"bc".as_slice()));
        assert_eq!(owned.raw_bytes(owned.nodes()[2]), Some(b"".as_slice()));
    }
}
