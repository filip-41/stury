//! YAML 1.2 `TreeTape`, `TreeFacts`, and `TapeProvenance` projector with explicit heap state
//! stacks, zero-copy `Cow` scalar decoding, small-mapping linear dedup, alias/merge-key
//! resolution, cycle detection, and byte-weighted expansion budgets.
//!
//! Both the lossless CST projector (`project_yaml_document_tape_with_limits`) and the zero-CST
//! fast path ([`parse_yaml_to_tape`], [`for_each_yaml_doc_tape`],
//! [`super::validate_yaml_with_limits`]) share one monomorphized [`Projector`] state machine
//! parameterized by [`YamlBackend`].

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
#[cfg(feature = "cst")]
use alloc::boxed::Box;
use alloc::collections::BTreeMap;
#[cfg(feature = "cst")]
use alloc::vec;
use alloc::vec::Vec;

#[cfg(feature = "cst")]
use super::parse::parse_tag_directive;
use super::parse::{
    DEFAULT_YAML_MAX_DEPTH, FastProps, MAX_TAG_HANDLES_PER_DOC, MAX_TAG_PREFIX_BYTES,
    YamlModePolicy, check_yaml_input_bytes, parse_yaml_with_policy_offset,
    record_fast_tag_directive, resolve_fast_tag,
};
#[cfg(feature = "cst")]
use super::scalar::YamlNumStyle;
use super::scalar::{
    ResolvedKey as RK, YamlScalarStyle as YSS, YamlScalarValue as YSV, classify_core_plain,
    classify_plain_for_schema, decode_block_scalar, decode_double_quoted_cow,
    decode_plain_scalar_cow, decode_single_quoted_cow, resolve_yaml_scalar_with_schema,
};
use super::{SK, TF, TK, TriviaPiece};
#[cfg(feature = "cst")]
use super::{
    alias_bytes, anchor_bytes, document_nodes, document_value_node, entry_key_node,
    entry_value_node, node_anchor_token, node_base_indent_col, node_tag_token,
    scalar_payload_token, token_style,
};
use crate::formats::yaml::YamlSchema;
use crate::model::columnar::hash::{hash_bytes, mix64};
#[cfg(feature = "cst")]
use crate::model::cst::editor::TapeProvenance;
#[cfg(feature = "cst")]
use crate::model::cst::helpers::record_token_comments_to_facts;
#[cfg(feature = "cst")]
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId, node_flags as NF};
use crate::model::diag::{CstLimitError, EditError as EE};
#[cfg(feature = "cst")]
use crate::model::facts::{FactKind as FK, FactSpan, FactStyle as FS, TreeFacts};
use crate::model::{
    DemandSink, NodeKind as NK, NodeRole as NR, SinkAction, TapeSink, TreeTape, ValidateSink,
    node_flags as tape_flags,
};

type DirectRegs<'a> = <TapeSink<'a> as DemandSink>::Regs;

const MAX_PROJECTION_DEPTH: usize = 128;
const MAX_ALIAS_DEPTH: usize = 64;
const MAX_ALIAS_EXPANSION_NODES: usize = 65_536;
const BASE_ALIAS_BYTES: usize = 16 * 1024 * 1024;
const MAX_INPUT_FOR_ALIAS_BUDGET: usize = 32 * 1024 * 1024;
const NODE_COST_BYTES: usize = 256;
const MAX_EXPANDED_TAG_BYTES: usize = 16 * 1024 * 1024;
const SMALL_MAP_DEDUP_THRESHOLD: usize = 16;

/// Resource caps enforced during YAML CST-to-`TreeTape` projection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct YamlProjectionLimits {
    /// Maximum total structural/alias/merge nesting depth.
    pub max_depth: usize,
    /// Maximum nested alias/merge dereference chain length.
    pub max_alias_depth: usize,
    /// Maximum total expanded nodes/entries visited across alias and merge expansions.
    pub max_alias_nodes: usize,
    /// Maximum cumulative byte-weighted cost across alias and merge expansions.
    pub max_alias_bytes: usize,
    /// Maximum `%TAG` handle declarations allowed per document.
    pub max_tag_handles: usize,
    /// Maximum byte length of a single `%TAG` prefix.
    pub max_tag_prefix_bytes: usize,
    /// Maximum cumulative expanded tag bytes allocated during projection.
    pub max_expanded_tag_bytes: usize,
    /// Whether YAML aliases (`*a`) and merge-key alias targets (`<<: *a`) are permitted.
    pub allow_aliases: bool,
}

impl YamlProjectionLimits {
    /// Computes default projection limits scaled safely to `src_len`.
    #[inline]
    #[must_use]
    pub const fn for_source_len(src_len: usize) -> Self {
        let clamped = if src_len < MAX_INPUT_FOR_ALIAS_BUDGET {
            src_len
        } else {
            MAX_INPUT_FOR_ALIAS_BUDGET
        };
        Self {
            max_depth: MAX_PROJECTION_DEPTH,
            max_alias_depth: MAX_ALIAS_DEPTH,
            max_alias_nodes: MAX_ALIAS_EXPANSION_NODES,
            max_alias_bytes: BASE_ALIAS_BYTES.saturating_add(16usize.saturating_mul(clamped)),
            max_tag_handles: MAX_TAG_HANDLES_PER_DOC,
            max_tag_prefix_bytes: MAX_TAG_PREFIX_BYTES,
            max_expanded_tag_bytes: MAX_EXPANDED_TAG_BYTES,
            allow_aliases: true,
        }
    }
}

impl Default for YamlProjectionLimits {
    #[inline]
    fn default() -> Self {
        Self::for_source_len(0)
    }
}

/// Policy governing duplicate mapping keys during YAML tape projection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DuplicateKeyPolicy {
    /// Later entry with the same resolved key overrides earlier ones.
    #[default]
    Last,
    /// First entry with a given resolved key wins; later duplicates are ignored.
    First,
    /// Preserve every entry in document order without deduplication.
    All,
    /// Reject mappings containing duplicate resolved keys with [`EE::SyntaxError`].
    Refuse,
}

impl DuplicateKeyPolicy {
    pub(crate) const fn from_u8(v: u8) -> Self {
        match v {
            1 => Self::First,
            2 => Self::Refuse,
            3 => Self::All,
            _ => Self::Last,
        }
    }
}

/// Structured YAML parse or projection failure carrying byte offset and duplicate-key flag.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct YamlErrorInfo {
    pub(crate) err: EE,
    pub(crate) offset: usize,
    pub(crate) duplicate_key: bool,
}

impl YamlErrorInfo {
    #[inline]
    pub(crate) const fn syntax(err: EE, offset: usize) -> Self {
        Self {
            err,
            offset,
            duplicate_key: false,
        }
    }

    #[inline]
    pub(crate) const fn duplicate(offset: usize) -> Self {
        Self {
            err: EE::SyntaxError,
            offset,
            duplicate_key: true,
        }
    }
}

/// Projects the first document of a YAML [`CstTree`] using [`DuplicateKeyPolicy::Last`].
#[cfg(feature = "cst")]
pub fn project_yaml_tape(
    tree: &CstTree,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_yaml_document_tape(tree, 0, DuplicateKeyPolicy::Last)
}

/// Projects the first document of a YAML [`CstTree`] using an explicit [`DuplicateKeyPolicy`].
#[cfg(feature = "cst")]
pub fn project_yaml_tape_with_policy(
    tree: &CstTree,
    dup_policy: DuplicateKeyPolicy,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_yaml_document_tape(tree, 0, dup_policy)
}

/// Projects document `doc_index` of a YAML stream [`CstTree`].
#[cfg(feature = "cst")]
pub fn project_yaml_document_tape(
    tree: &CstTree,
    doc_index: usize,
    dup_policy: DuplicateKeyPolicy,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_yaml_document_tape_with_limits(
        tree,
        doc_index,
        dup_policy,
        YamlProjectionLimits::for_source_len(tree.source().len()),
    )
}

/// Projects document `doc_index` of a YAML stream [`CstTree`] with explicit [`YamlProjectionLimits`].
#[cfg(feature = "cst")]
pub fn project_yaml_document_tape_with_limits(
    tree: &CstTree,
    doc_index: usize,
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_yaml_document_tape_with_limits_and_schema(
        tree,
        doc_index,
        dup_policy,
        limits,
        YamlSchema::Core,
    )
}

/// Projects document `doc_index` of a YAML stream [`CstTree`] under `schema`.
#[cfg(feature = "cst")]
pub fn project_yaml_document_tape_with_schema(
    tree: &CstTree,
    doc_index: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    project_yaml_document_tape_with_limits_and_schema(
        tree,
        doc_index,
        dup_policy,
        YamlProjectionLimits::for_source_len(tree.source().len()),
        schema,
    )
}

/// Projects document `doc_index` of a YAML stream [`CstTree`] with explicit
/// [`YamlProjectionLimits`] and [`YamlSchema`].
#[cfg(feature = "cst")]
pub fn project_yaml_document_tape_with_limits_and_schema(
    tree: &CstTree,
    doc_index: usize,
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EE> {
    let docs = document_nodes(tree);
    let doc_nid = *docs.get(doc_index).ok_or(EE::NotFound)?;
    let root_val = document_value_node(tree, doc_nid).ok_or(EE::InvalidTarget)?;
    if !limits.allow_aliases {
        let mut has_alias = false;
        super::anchors::walk_preorder(tree, vec![root_val], |nid| {
            if tree.is_kind(nid, SK::YAML_ALIAS) {
                has_alias = true;
                return false;
            }
            true
        });
        if has_alias {
            return Err(EE::SyntaxError);
        }
    }
    let mut tag_handles = BTreeMap::new();
    for &c in tree.children_of(doc_nid) {
        if let Some(tid) = c
            .as_node()
            .filter(|&n| tree.is_kind(n, SK::YAML_DIRECTIVE))
            .and_then(|n| tree.first_token(n))
            && let Ok(text) = core::str::from_utf8(tree.token_bytes(tid))
            && let Some((handle, pfx)) = parse_tag_directive(text, limits.max_tag_prefix_bytes)?
        {
            if tag_handles.len() >= limits.max_tag_handles {
                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
            }
            if tag_handles.insert(handle, pfx).is_some() {
                return Err(EE::SyntaxError);
            }
        }
    }
    let mut backend = CstBackend {
        tree,
        root_val,
        facts: TreeFacts::with_seed(tree.index_seed()),
        prov: Vec::with_capacity(tree.nodes().len()),
        anchor_timeline: None,
        tag_handles,
    };
    backend.record_child_token_comments(doc_nid, 0);
    if doc_index + 1 == docs.len()
        && let Some(eof) = tree
            .last_child_token(tree.root())
            .filter(|&t| tree.is_tok_kind(t, TK::EOF))
    {
        backend.record_token_comments(eof, 0);
    }
    let (sink, mut backend) = Projector::new(
        backend,
        TapeSink::new(tree.source().as_bytes()),
        dup_policy,
        limits,
        schema,
    )
    .run()?;
    let root_close = tree
        .last_token(root_val)
        .and_then(|t| tree.token(t))
        .map_or(tree.source().len() as u64, |t| t.span.end() as u64);
    let tape = sink
        .finish(root_close)
        .map_err(|_| EE::Limit(CstLimitError::NodeLimitExceeded))?;
    backend.facts.finalize();
    Ok((
        tape,
        (!backend.facts.is_empty()).then_some(backend.facts),
        backend.prov,
    ))
}

// ---------------------------------------------------------------------------
// Shared key-dedup, scalar-decode, timeline, and budget primitives
// ---------------------------------------------------------------------------

#[inline(always)]
fn charge_budget(acc: &mut usize, add: usize, limit: usize) -> Result<(), EE> {
    let next = acc.saturating_add(add);
    (next <= limit)
        .then(|| *acc = next)
        .ok_or(EE::Limit(CstLimitError::NodeLimitExceeded))
}

#[inline]
fn hash_resolved_key(rk: &RK<'_>, seed: u64) -> u64 {
    match rk {
        RK::Null => mix64(seed ^ 0x1111_2222_3333_4444),
        RK::Bool(b) => mix64(
            seed ^ if *b {
                0x5555_6666_7777_8888
            } else {
                0x9999_aaaa_bbbb_cccc
            },
        ),
        RK::Int(b) => hash_bytes(b.as_ref(), seed ^ 0x2222_3333_4444_5555),
        RK::Float(b) => hash_bytes(b.as_ref(), seed ^ 0x3333_4444_5555_6666),
        RK::String(b) => hash_bytes(b.as_ref(), seed ^ 0x4444_5555_6666_7777),
        RK::Complex(b) => hash_bytes(b.as_ref(), seed ^ 0x5555_6666_7777_8888),
    }
}

fn probe_slot(slots: &[u32], rk: &RK<'_>, seed: u64, mut eq: impl FnMut(usize) -> bool) -> usize {
    let mask = slots.len() - 1;
    let mut idx = (hash_resolved_key(rk, seed) as usize) & mask;
    while slots[idx] != u32::MAX && !eq(slots[idx] as usize) {
        idx = (idx + 1) & mask;
    }
    idx
}

fn reset_hash_slots(slots: &mut Vec<u32>, len: usize) {
    slots.clear();
    if len > SMALL_MAP_DEDUP_THRESHOLD {
        slots.resize(len.saturating_mul(2).next_power_of_two().max(32), u32::MAX);
    }
}

fn dedup_entries<M>(
    entries: &mut [MapEntry<'_, M>],
    policy: DuplicateKeyPolicy,
    seed: u64,
    slots: &mut Vec<u32>,
) -> Result<(), u32> {
    if policy == DuplicateKeyPolicy::All {
        return Ok(());
    }
    reset_hash_slots(slots, entries.len());
    let use_hash = !slots.is_empty();
    for i in 0..entries.len() {
        let Some(rk_i) = entries[i].rk.as_ref() else {
            continue;
        };
        let (slot_idx, prev_opt) = if use_hash {
            let idx = probe_slot(slots, rk_i, seed, |j| entries[j].rk.as_ref() == Some(rk_i));
            (idx, (slots[idx] != u32::MAX).then_some(slots[idx] as usize))
        } else {
            (
                0,
                (0..i).find(|&j| entries[j].keep && entries[j].rk.as_ref() == Some(rk_i)),
            )
        };
        match prev_opt {
            Some(prev) => match policy {
                DuplicateKeyPolicy::Refuse => return Err(entries[i].entry),
                DuplicateKeyPolicy::First => entries[i].keep = false,
                DuplicateKeyPolicy::Last => {
                    entries[prev].keep = false;
                    if use_hash {
                        slots[slot_idx] = i as u32;
                    }
                }
                DuplicateKeyPolicy::All => {}
            },
            None if use_hash => slots[slot_idx] = i as u32,
            None => {}
        }
    }
    Ok(())
}

struct KeySet<'a> {
    keys: Vec<RK<'a>>,
    slots: Vec<u32>,
}

impl<'a> KeySet<'a> {
    const fn new() -> Self {
        Self {
            keys: Vec::new(),
            slots: Vec::new(),
        }
    }

    fn contains(&self, rk: &RK<'_>, seed: u64) -> bool {
        if self.slots.is_empty() {
            self.keys.iter().any(|k| k == rk)
        } else {
            self.slots[probe_slot(&self.slots, rk, seed, |j| &self.keys[j] == rk)] != u32::MAX
        }
    }

    fn insert(&mut self, rk: RK<'a>, seed: u64) -> bool {
        if self.contains(&rk, seed) {
            return false;
        }
        let pos = self.keys.len() as u32;
        self.keys.push(rk);
        if self.keys.len() > SMALL_MAP_DEDUP_THRESHOLD {
            if self.slots.len() < self.keys.len().saturating_mul(2) {
                reset_hash_slots(&mut self.slots, self.keys.len());
                for (i, k) in self.keys.iter().enumerate() {
                    let s = probe_slot(&self.slots, k, seed, |j| &self.keys[j] == k);
                    self.slots[s] = i as u32;
                }
            } else {
                let k = &self.keys[pos as usize];
                let s = probe_slot(&self.slots, k, seed, |j| &self.keys[j] == k);
                self.slots[s] = pos;
            }
        }
        true
    }
}

struct AnchorTimeline<'a> {
    #[cfg(feature = "cst")]
    preorder: Vec<u32>,
    by_name: BTreeMap<&'a [u8], Vec<(u32, u32)>>,
}

impl<'a> AnchorTimeline<'a> {
    #[inline]
    fn latest_before(&self, name: &[u8], before_pos: u32) -> Option<u32> {
        let list = self.by_name.get(name)?;
        let idx = list.partition_point(|&(p, _)| p < before_pos);
        idx.checked_sub(1).map(|i| list[i].1)
    }
}

#[inline]
fn ysv_byte_len(v: &YSV<'_>) -> usize {
    match v {
        YSV::Null | YSV::Bool(_) | YSV::NonFinite(_) => 0,
        YSV::Int(b, _) | YSV::Float(b) | YSV::String(b) => b.len(),
    }
}

fn skip_yaml_ws_comments(mut s: &[u8]) -> &[u8] {
    while let Some(&b) = s.first() {
        if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
            s = &s[1..];
        } else if b == b'#' {
            let end = s
                .iter()
                .position(|&c| matches!(c, b'\r' | b'\n'))
                .unwrap_or(s.len());
            s = &s[end..];
        } else {
            break;
        }
    }
    s
}

#[derive(Default)]
struct StreamBudget {
    expanded_nodes: usize,
    expanded_bytes: usize,
    expanded_tag_bytes: usize,
}

const DEFAULT_YAML_SEED: u64 = 0x9E37_79B9_7F4A_7C15;

pub(crate) type DecodedCow<'a> = (Cow<'a, [u8]>, Option<(usize, usize)>);

pub(crate) fn decode_scalar_token_cow(
    raw: &[u8],
    style: YSS,
    parent_indent: usize,
) -> Result<DecodedCow<'_>, EE> {
    match style {
        YSS::Plain => Ok((decode_plain_scalar_cow(raw), None)),
        YSS::Single => Ok((decode_single_quoted_cow(raw)?, None)),
        YSS::Double => Ok((decode_double_quoted_cow(raw)?, None)),
        YSS::Literal | YSS::Folded => {
            let d = decode_block_scalar(raw, parent_indent)?;
            Ok((Cow::Owned(d.bytes), d.header_comment))
        }
    }
}

#[cfg(feature = "cst")]
pub(crate) fn decode_scalar_token(
    raw: &[u8],
    style: YSS,
    parent_indent: usize,
) -> Result<Vec<u8>, EE> {
    decode_scalar_token_cow(raw, style, parent_indent).map(|(b, _)| b.into_owned())
}

// ---------------------------------------------------------------------------
// Unified zero-cost YAML projector core
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ProjKind {
    Scalar,
    Alias,
    Seq,
    Map,
}

#[cfg_attr(not(feature = "cst"), allow(dead_code))]
#[derive(Debug, Clone, Copy)]
#[cfg_attr(not(feature = "cst"), allow(dead_code))]
enum ProvCtx {
    Direct,
    Alias(u32, u32),
    Inherited(u32, u32),
    InlineInherited(u32, u32),
}

impl ProvCtx {
    #[inline(always)]
    const fn is_inline_unvisited(self) -> bool {
        matches!(self, Self::Direct | Self::InlineInherited(..))
    }
}

enum RawMapEntry {
    Entry { entry: u32, key: u32, val: u32 },
    Merge(u32),
}

struct PreparedScalar<'a, M> {
    #[cfg(feature = "cst")]
    nid: u32,
    off: u64,
    raw: &'a [u8],
    style: YSS,
    val: YSV<'a>,
    meta: M,
}

#[cfg(feature = "cst")]
struct KeyAliasTrace {
    first: (u32, u32),
    visits: Vec<(u32, usize)>,
}

enum PreparedKeyAlias {
    None,
    Fast,
    #[cfg(feature = "cst")]
    Traced(Box<KeyAliasTrace>),
}

impl PreparedKeyAlias {
    #[inline(always)]
    const fn is_alias(&self) -> bool {
        !matches!(self, Self::None)
    }

    fn record_hop(&mut self, has_facts: bool, alias_nid: u32, target_nid: u32, name_len: usize) {
        #[cfg(feature = "cst")]
        if has_facts {
            match self {
                Self::Traced(t) => t.visits.push((alias_nid, name_len)),
                _ => {
                    *self = Self::Traced(Box::new(KeyAliasTrace {
                        first: (alias_nid, target_nid),
                        visits: vec![(alias_nid, name_len)],
                    }));
                }
            }
            return;
        }
        let _ = (has_facts, alias_nid, target_nid, name_len);
        *self = Self::Fast;
    }

    #[inline(always)]
    fn resolve_ctx(&self, outer: ProvCtx) -> ProvCtx {
        #[cfg(feature = "cst")]
        if let (ProvCtx::Direct, Self::Traced(t)) = (outer, self) {
            return ProvCtx::Alias(t.first.0, t.first.1);
        }
        #[cfg(not(feature = "cst"))]
        let _ = self;
        outer
    }

    #[inline(always)]
    fn replay_visits<'a, B: YamlBackend<'a>>(&self, backend: &mut B) {
        #[cfg(feature = "cst")]
        if let Self::Traced(t) = self {
            for &(alias_nid, name_len) in &t.visits {
                backend.on_alias_visit(alias_nid, name_len);
            }
        }
        #[cfg(not(feature = "cst"))]
        let _ = backend;
    }
}

enum PreparedKeyBody<'a, M> {
    Scalar(PreparedScalar<'a, M>),
    Complex(u32, Cow<'a, [u8]>),
}

struct PreparedKey<'a, M> {
    body: PreparedKeyBody<'a, M>,
    alias: PreparedKeyAlias,
}

struct MapEntry<'a, M> {
    entry: u32,
    val: u32,
    rk: Option<RK<'a>>,
    prepared: Option<PreparedKey<'a, M>>,
    keep: bool,
    inline_direct: bool,
}

enum EmitTask<'a, M> {
    Node(u32, ProvCtx),
    PreparedKey(Option<u32>, PreparedKey<'a, M>, ProvCtx),
    TokenComments(u32),
    ExpandMerge(u32, u32, ProvCtx),
    PopMergeFrame,
    CloseContainer(u64, NK),
    PopAlias,
}

enum MergeTask {
    Target(u32, usize, bool, bool),
    PopAlias,
    PopContainer,
}

type RawScalarParts<'a, M> = (u64, &'a [u8], YSS, usize, M);

trait YamlBackend<'a>: Sized {
    type Tree: Copy;
    type ScalarMeta;
    const HAS_FACTS: bool = false;
    const DEPTH_ERR: CstLimitError = CstLimitError::NodeLimitExceeded;

    fn tree(&self) -> Self::Tree;
    fn hash_seed(&self) -> u64;
    fn root_node(&self) -> Result<u32, EE>;
    fn tag_handles(&self) -> &BTreeMap<&'a str, &'a str>;
    fn node_kind(tree: Self::Tree, nid: u32) -> Result<ProjKind, EE>;
    fn alias_name_bytes(tree: Self::Tree, nid: u32) -> Result<&'a [u8], EE>;
    fn tag_str(tree: Self::Tree, nid: u32) -> Result<Option<&'a str>, EE>;
    fn scalar_parts(tree: Self::Tree, nid: u32)
    -> Result<RawScalarParts<'a, Self::ScalarMeta>, EE>;
    fn map_len(tree: Self::Tree, nid: u32) -> usize;
    fn map_entry_at(tree: Self::Tree, nid: u32, idx: usize) -> Result<Option<RawMapEntry>, EE>;
    fn seq_len(tree: Self::Tree, nid: u32) -> usize;
    fn seq_items_exceed(tree: Self::Tree, nid: u32, max_items: usize) -> bool;
    fn seq_item_at(tree: Self::Tree, nid: u32, idx: usize) -> Option<(Option<u32>, u32)>;
    fn canonical_complex_key(
        tree: Self::Tree,
        nid: u32,
        max_bytes: Option<usize>,
    ) -> Result<Cow<'a, [u8]>, EE>;
    fn alias_direct_pos(&mut self, alias_nid: u32) -> u32;
    fn timeline(&self) -> Option<&AnchorTimeline<'a>>;
    fn on_container_header(&mut self, nid: u32, ctx: ProvCtx) -> Result<(u64, u64), EE>;

    #[inline(always)]
    fn is_synth(_: &Self::ScalarMeta) -> bool {
        false
    }
    #[inline(always)]
    fn set_header_comment(_: &mut Self::ScalarMeta, _: Option<(usize, usize)>) {}
    #[inline(always)]
    fn on_push_prov(&mut self, _: u32, _: ProvCtx) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn on_scalar_emit(
        &mut self,
        _: &PreparedScalar<'a, Self::ScalarMeta>,
        _: ProvCtx,
    ) -> Result<(), EE> {
        Ok(())
    }
    #[inline(always)]
    fn on_alias_visit(&mut self, _: u32, _: usize) {}
    #[inline(always)]
    fn on_token_comments(&mut self, _: u32) {}
}

struct Projector<'a, B: YamlBackend<'a>, S: DemandSink> {
    backend: B,
    sink: S,
    regs: S::Regs,
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
    hash_seed: u64,
    depth: usize,
    active_containers: Vec<u32>,
    expanding: Vec<u32>,
    expanded_nodes: usize,
    expanded_bytes: usize,
    expanded_tag_bytes: usize,
    merge_frames: Vec<(KeySet<'a>, KeySet<'a>)>,
    scratch_direct: Vec<MapEntry<'a, B::ScalarMeta>>,
    scratch_hash_slots: Vec<u32>,
    scratch_merge_out: Vec<MapEntry<'a, B::ScalarMeta>>,
    scratch_merge_local: Vec<MapEntry<'a, B::ScalarMeta>>,
    scratch_merge_stack: Vec<MergeTask>,
    scratch_validate_stack: Vec<(u32, usize)>,
    dup_entry: Option<u32>,
}

impl<'a, B: YamlBackend<'a>, S: DemandSink> Projector<'a, B, S> {
    fn new(
        backend: B,
        mut sink: S,
        dup_policy: DuplicateKeyPolicy,
        limits: YamlProjectionLimits,
        schema: YamlSchema,
    ) -> Self {
        let (regs, hash_seed) = (sink.init_regs(), backend.hash_seed());
        Self {
            backend,
            sink,
            regs,
            dup_policy,
            limits,
            schema,
            hash_seed,
            depth: 0,
            active_containers: Vec::new(),
            expanding: Vec::new(),
            expanded_nodes: 0,
            expanded_bytes: 0,
            expanded_tag_bytes: 0,
            merge_frames: Vec::new(),
            scratch_direct: Vec::new(),
            scratch_hash_slots: Vec::new(),
            scratch_merge_out: Vec::new(),
            scratch_merge_local: Vec::new(),
            scratch_merge_stack: Vec::new(),
            scratch_validate_stack: Vec::new(),
            dup_entry: None,
        }
    }

    #[inline(always)]
    fn enter_depth(&mut self) -> Result<(), EE> {
        if self.depth >= self.limits.max_depth {
            return Err(EE::Limit(B::DEPTH_ERR));
        }
        self.depth += 1;
        Ok(())
    }
    #[inline(always)]
    fn charge_expansion_bytes(&mut self, bytes: usize) -> Result<(), EE> {
        charge_budget(&mut self.expanded_bytes, bytes, self.limits.max_alias_bytes)
    }
    #[inline(always)]
    fn charge_expansion_node(&mut self, extra_bytes: usize) -> Result<(), EE> {
        charge_budget(&mut self.expanded_nodes, 1, self.limits.max_alias_nodes)?;
        self.charge_expansion_bytes(NODE_COST_BYTES.saturating_add(extra_bytes))
    }
    #[inline(always)]
    fn check_act(&mut self, (regs, act): (S::Regs, SinkAction)) -> Result<(), EE> {
        self.regs = regs;
        (act == SinkAction::Continue)
            .then_some(())
            .ok_or(EE::Limit(CstLimitError::NodeLimitExceeded))
    }

    #[inline(always)]
    fn emit_open(&mut self, nid: u32, lo: u64, kind: NK, ctx: ProvCtx) -> Result<(), EE> {
        self.backend.on_push_prov(nid, ctx)?;
        let open = self.sink.on_open(self.regs, lo, kind, NR::Value);
        self.check_act(open)
    }

    #[inline(always)]
    fn emit_atom(
        &mut self,
        zero_copy: bool,
        off: u64,
        bytes: &[u8],
        kind: NK,
        role: NR,
        flags: u16,
    ) -> Result<(), EE> {
        let act = if zero_copy {
            self.sink
                .on_scalar(self.regs, off, bytes.len() as u32, kind, role, flags)
        } else {
            self.sink
                .on_scalar_bytes(self.regs, bytes, kind, role, flags)
        };
        self.check_act(act)
    }

    fn resolve_tag(&mut self, nid: u32) -> Result<Option<Cow<'a, str>>, EE> {
        let Some(raw) = B::tag_str(self.backend.tree(), nid)? else {
            return Ok(None);
        };
        resolve_fast_tag(
            raw,
            self.backend.tag_handles(),
            &mut self.expanded_tag_bytes,
            self.limits.max_expanded_tag_bytes,
        )
        .map(Some)
    }

    fn lookup_anchor_at(&mut self, alias_nid: u32) -> Result<(&'a [u8], u32), EE> {
        if !self.limits.allow_aliases {
            return Err(EE::SyntaxError);
        }
        let name = B::alias_name_bytes(self.backend.tree(), alias_nid)?;
        let pos = self.backend.alias_direct_pos(alias_nid);
        let target = self
            .backend
            .timeline()
            .and_then(|tl| tl.latest_before(name, pos))
            .ok_or(EE::SyntaxError)?;
        Ok((name, target))
    }

    fn push_alias_target(&mut self, target: u32) -> Result<(), EE> {
        if self.active_containers.contains(&target) || self.expanding.contains(&target) {
            return Err(EE::SyntaxError);
        }
        if self.expanding.len() >= self.limits.max_alias_depth {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        self.expanding.push(target);
        Ok(())
    }

    fn prepare_scalar(
        &mut self,
        nid: u32,
        charge: bool,
    ) -> Result<PreparedScalar<'a, B::ScalarMeta>, EE> {
        let (off, raw, style, parent_indent, mut meta) = B::scalar_parts(self.backend.tree(), nid)?;
        if charge {
            self.charge_expansion_bytes(raw.len())?;
        }
        let (decoded, header_comment) = decode_scalar_token_cow(raw, style, parent_indent)?;
        let tag = self.resolve_tag(nid)?;
        let val = resolve_yaml_scalar_with_schema(decoded, style, tag.as_deref(), self.schema)?;
        if charge {
            let dec_len = ysv_byte_len(&val);
            if dec_len > raw.len() {
                self.charge_expansion_bytes(dec_len - raw.len())?;
            }
        }
        B::set_header_comment(&mut meta, header_comment);
        Ok(PreparedScalar {
            #[cfg(feature = "cst")]
            nid,
            off,
            raw,
            style,
            val,
            meta,
        })
    }

    fn prepare_key_scalar(
        &mut self,
        nid: u32,
        charge: bool,
    ) -> Result<(RK<'a>, PreparedScalar<'a, B::ScalarMeta>), EE> {
        let sc = self.prepare_scalar(nid, charge)?;
        let rk = RK::from_scalar(&sc.val);
        Ok((rk, sc))
    }

    fn emit_prepared_scalar(
        &mut self,
        sc: PreparedScalar<'a, B::ScalarMeta>,
        role: NR,
        ctx: ProvCtx,
    ) -> Result<(), EE> {
        self.backend.on_scalar_emit(&sc, ctx)?;
        let synth = B::is_synth(&sc.meta);
        match sc.val {
            YSV::Null => self.emit_atom(
                !synth,
                sc.off,
                if synth { b"null" } else { b"" },
                NK::Null,
                role,
                0,
            ),
            YSV::Bool(b) => {
                let (k, lit): (_, &[u8]) = if b {
                    (NK::True, b"true")
                } else {
                    (NK::False, b"false")
                };
                self.emit_atom(!synth, sc.off, if synth { lit } else { sc.raw }, k, role, 0)
            }
            YSV::Int(dec, _) => {
                let dec_b = dec.as_ref();
                let fl = if dec_b.strip_prefix(b"-").unwrap_or(dec_b).len() <= 18 {
                    tape_flags::INT_FAST
                } else {
                    0
                };
                self.emit_atom(
                    !synth && dec_b == sc.raw,
                    sc.off,
                    dec_b,
                    NK::Number,
                    role,
                    fl,
                )
            }
            YSV::Float(dec) => self.emit_atom(
                !synth && dec.as_ref() == sc.raw,
                sc.off,
                dec.as_ref(),
                NK::Number,
                role,
                tape_flags::HAS_FRAC_OR_EXP,
            ),
            YSV::NonFinite(f) => {
                let act = self
                    .sink
                    .on_typed_scalar(self.regs, f.to_bits(), 0, NK::Float, role, 0);
                self.check_act(act)
            }
            YSV::String(bytes) => {
                let slice = bytes.as_ref();
                let fl = if slice.is_ascii() {
                    tape_flags::PURE_ASCII
                } else {
                    0
                };
                self.emit_atom(
                    !synth && sc.style == YSS::Plain && slice == sc.raw,
                    sc.off,
                    slice,
                    NK::String,
                    role,
                    fl,
                )
            }
        }
    }

    fn validate_scalar_tag(&mut self, nid: u32, charge_expanded: bool) -> Result<(), EE> {
        let tree = self.backend.tree();
        if let Some(tag) = self.resolve_tag(nid)? {
            let (_, raw, style, parent_indent, _) = B::scalar_parts(tree, nid)?;
            if charge_expanded {
                // Conservative DoS-budget charging: decode bytes plus canonical `repr.len()` below.
                self.charge_expansion_bytes(raw.len())?;
            }
            let (decoded, _) = decode_scalar_token_cow(raw, style, parent_indent)?;
            let val =
                resolve_yaml_scalar_with_schema(decoded, style, Some(tag.as_ref()), self.schema)?;
            if charge_expanded {
                let dec_len = ysv_byte_len(&val);
                if dec_len > raw.len() {
                    self.charge_expansion_bytes(dec_len - raw.len())?;
                }
            }
        }
        Ok(())
    }

    /// Iteratively validates tags (including scalar tag-value compatibility and
    /// `max_expanded_tag_bytes`), alias lookups, ancestor-cycle guards, structural depth, and
    /// (when `charge_expanded` is true) alias/merge expansion budgets across `root` and all its
    /// syntactic descendants without expanding alias targets.
    ///
    /// Duplicate mapping keys inside unemitted subtrees (shadowed direct/inline-merge values
    /// and complex keys) are intentionally not checked here, keeping behavior consistent
    /// across `parse_yaml_to_tape`, `validate_yaml`, and CST projection.
    fn validate_subtree_tags_and_aliases(
        &mut self,
        root: u32,
        charge_expanded: bool,
    ) -> Result<(), EE> {
        let tree = self.backend.tree();
        match B::node_kind(tree, root)? {
            ProjKind::Scalar => {
                if charge_expanded {
                    self.charge_expansion_node(0)?;
                }
                return self.validate_scalar_tag(root, charge_expanded);
            }
            ProjKind::Alias => {
                if charge_expanded {
                    self.charge_expansion_node(0)?;
                }
                let (_, target) = self.lookup_anchor_at(root)?;
                if self.active_containers.contains(&target) || self.expanding.contains(&target) {
                    return Err(EE::SyntaxError);
                }
                return Ok(());
            }
            ProjKind::Seq | ProjKind::Map => {}
        }
        let saved_active = self.active_containers.len();
        let base_depth = self.depth;
        let mut stack = core::mem::take(&mut self.scratch_validate_stack);
        stack.clear();
        stack.push((root, base_depth));
        let res: Result<(), EE> = (|| {
            while let Some((nid, depth)) = stack.pop() {
                self.active_containers
                    .truncate(saved_active + (depth - base_depth));
                if charge_expanded {
                    self.charge_expansion_node(0)?;
                }
                match B::node_kind(tree, nid)? {
                    ProjKind::Scalar => {
                        self.validate_scalar_tag(nid, charge_expanded)?;
                    }
                    ProjKind::Alias => {
                        let (_, target) = self.lookup_anchor_at(nid)?;
                        if self.active_containers.contains(&target)
                            || self.expanding.contains(&target)
                        {
                            return Err(EE::SyntaxError);
                        }
                    }
                    ProjKind::Seq => {
                        let next_depth = depth.saturating_add(1);
                        if next_depth > self.limits.max_depth {
                            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                        }
                        self.resolve_tag(nid)?;
                        if charge_expanded {
                            let rem = self.remaining_expansion_nodes();
                            if B::seq_items_exceed(tree, nid, rem.saturating_sub(stack.len())) {
                                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                            }
                        }
                        self.active_containers.push(nid);
                        for idx in (0..B::seq_len(tree, nid)).rev() {
                            if let Some((Some(vn), _)) = B::seq_item_at(tree, nid, idx) {
                                stack.push((vn, next_depth));
                            }
                        }
                    }
                    ProjKind::Map => {
                        let next_depth = depth.saturating_add(1);
                        if next_depth > self.limits.max_depth {
                            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                        }
                        self.resolve_tag(nid)?;
                        let rem = if charge_expanded {
                            self.remaining_expansion_nodes()
                        } else {
                            usize::MAX
                        };
                        self.active_containers.push(nid);
                        for idx in (0..B::map_len(tree, nid)).rev() {
                            match B::map_entry_at(tree, nid, idx)? {
                                Some(RawMapEntry::Entry { key, val, .. }) => {
                                    if stack.len().saturating_add(2) > rem {
                                        return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                                    }
                                    stack.push((val, next_depth));
                                    stack.push((key, next_depth));
                                }
                                Some(RawMapEntry::Merge(mv)) => {
                                    if stack.len().saturating_add(1) > rem {
                                        return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                                    }
                                    stack.push((mv, next_depth));
                                }
                                None => {}
                            }
                        }
                    }
                }
            }
            Ok(())
        })();
        self.active_containers.truncate(saved_active);
        stack.clear();
        self.scratch_validate_stack = stack;
        res
    }

    #[inline(always)]
    fn remaining_expansion_nodes(&self) -> usize {
        let rem_nodes = self
            .limits
            .max_alias_nodes
            .saturating_sub(self.expanded_nodes);
        let rem_by_bytes = self
            .limits
            .max_alias_bytes
            .saturating_sub(self.expanded_bytes)
            / NODE_COST_BYTES;
        rem_nodes.min(rem_by_bytes)
    }

    /// Emits a complex (`Seq`/`Map`) mapping key whose subtree tags, aliases, and canonical
    /// representation were already validated and accounted for in [`Self::resolve_key_prepared`].
    fn emit_complex_key(&mut self, nid: u32, repr: &[u8], ctx: ProvCtx) -> Result<(), EE> {
        self.backend.on_push_prov(nid, ctx)?;
        let fl = if repr.is_ascii() {
            tape_flags::PURE_ASCII
        } else {
            0
        };
        let act = self
            .sink
            .on_scalar_bytes(self.regs, repr, NK::String, NR::Key, fl);
        self.check_act(act)
    }

    fn resolve_key_prepared(
        &mut self,
        key_nid: u32,
        expanded: bool,
    ) -> Result<(RK<'a>, PreparedKey<'a, B::ScalarMeta>), EE> {
        let tree = self.backend.tree();
        if B::node_kind(tree, key_nid)? == ProjKind::Scalar {
            if expanded {
                self.charge_expansion_node(0)?;
            }
            let (rk, sc) = self.prepare_key_scalar(key_nid, expanded)?;
            return Ok((
                rk,
                PreparedKey {
                    body: PreparedKeyBody::Scalar(sc),
                    alias: PreparedKeyAlias::None,
                },
            ));
        }
        let (mut cur, saved_exp_len) = (key_nid, self.expanding.len());
        let mut alias = PreparedKeyAlias::None;
        let res = (|| -> Result<(RK<'a>, PreparedKeyBody<'a, B::ScalarMeta>), EE> {
            loop {
                let charge = expanded || alias.is_alias();
                match B::node_kind(tree, cur)? {
                    ProjKind::Scalar => {
                        if expanded {
                            // Charge the resolved scalar alongside alias hops for parity with `EmitTask::Node`.
                            self.charge_expansion_node(0)?;
                        }
                        let (rk, sc) = self.prepare_key_scalar(cur, charge)?;
                        return Ok((rk, PreparedKeyBody::Scalar(sc)));
                    }
                    ProjKind::Alias => {
                        self.charge_expansion_node(0)?;
                        let (name, target) = self.lookup_anchor_at(cur)?;
                        self.push_alias_target(target)?;
                        alias.record_hop(B::HAS_FACTS, cur, target, name.len());
                        cur = target;
                    }
                    ProjKind::Seq | ProjKind::Map => {
                        self.validate_subtree_tags_and_aliases(cur, charge)?;
                        let budget = charge.then(|| {
                            self.limits
                                .max_alias_bytes
                                .saturating_sub(self.expanded_bytes)
                        });
                        let repr = B::canonical_complex_key(tree, cur, budget)?;
                        if charge {
                            // Conservative DoS-budget charge on top of any tagged scalar bytes decoded above.
                            self.charge_expansion_bytes(repr.len())?;
                        }
                        return Ok((
                            RK::Complex(repr.clone()),
                            PreparedKeyBody::Complex(cur, repr),
                        ));
                    }
                }
            }
        })();
        self.expanding.truncate(saved_exp_len);
        let (rk, body) = res?;
        Ok((rk, PreparedKey { body, alias }))
    }

    #[inline(always)]
    fn push_prepared_entry(
        stack: &mut Vec<EmitTask<'a, B::ScalarMeta>>,
        comment_nid: Option<u32>,
        prepared: PreparedKey<'a, B::ScalarMeta>,
        vn: u32,
        ctx: ProvCtx,
    ) {
        stack.push(EmitTask::PreparedKey(comment_nid, prepared, ctx));
        stack.push(EmitTask::Node(vn, ctx));
    }

    fn push_mapping_tasks(
        &mut self,
        nid: u32,
        ctx: ProvCtx,
        stack: &mut Vec<EmitTask<'a, B::ScalarMeta>>,
    ) -> Result<(), EE> {
        let is_direct = matches!(ctx, ProvCtx::Direct);
        self.resolve_tag(nid)?;
        let (lo, close_off) = self.backend.on_container_header(nid, ctx)?;
        let mut direct = core::mem::take(&mut self.scratch_direct);
        let mut slots = core::mem::take(&mut self.scratch_hash_slots);
        direct.clear();

        let tree = self.backend.tree();
        self.active_containers.push(nid);
        let res: Result<(), EE> = (|| {
            let mut has_any_merge = false;
            for idx in 0..B::map_len(tree, nid) {
                let Some(item) = B::map_entry_at(tree, nid, idx)? else {
                    continue;
                };
                match item {
                    RawMapEntry::Merge(val) => {
                        has_any_merge = true;
                        direct.push(MapEntry {
                            entry: 0,
                            val,
                            rk: None,
                            prepared: None,
                            keep: true,
                            inline_direct: false,
                        });
                    }
                    RawMapEntry::Entry { entry, key, val } => {
                        let (rk, prepared) = self.resolve_key_prepared(key, !is_direct)?;
                        direct.push(MapEntry {
                            entry,
                            val,
                            rk: Some(rk),
                            prepared: Some(prepared),
                            keep: true,
                            inline_direct: false,
                        });
                    }
                }
            }
            let seed = self.hash_seed;
            if let Err(dup_nid) = dedup_entries(&mut direct, self.dup_policy, seed, &mut slots) {
                self.dup_entry = Some(dup_nid);
                return Err(EE::SyntaxError);
            }
            self.emit_open(nid, lo, NK::Object, ctx)?;
            stack.push(EmitTask::CloseContainer(close_off, NK::Object));
            if has_any_merge {
                let mut direct_keys = KeySet::new();
                for entry in direct.iter_mut() {
                    if entry.keep
                        && let Some(rk) = entry.rk.take()
                    {
                        direct_keys.insert(rk, seed);
                    }
                }
                self.merge_frames.push((direct_keys, KeySet::new()));
                stack.push(EmitTask::PopMergeFrame);
            }
            let mark = stack.len();
            for entry in &mut direct {
                if !entry.keep {
                    if ctx.is_inline_unvisited() {
                        self.validate_subtree_tags_and_aliases(entry.val, false)?;
                    }
                    if !is_direct {
                        self.charge_expansion_node(0)?;
                    }
                    continue;
                }
                if let Some(prepared) = entry.prepared.take() {
                    let cn = B::HAS_FACTS.then_some(entry.entry);
                    Self::push_prepared_entry(stack, cn, prepared, entry.val, ctx);
                } else {
                    stack.push(EmitTask::ExpandMerge(nid, entry.val, ctx));
                }
            }
            stack[mark..].reverse();
            Ok(())
        })();
        direct.clear();
        (self.scratch_direct, self.scratch_hash_slots) = (direct, slots);
        if res.is_err() {
            self.active_containers.pop();
        }
        res
    }

    fn collect_merge_entries(
        &mut self,
        root_target: u32,
        is_direct_map: bool,
        out: &mut Vec<MapEntry<'a, B::ScalarMeta>>,
    ) -> Result<(), EE> {
        let mut stack = core::mem::take(&mut self.scratch_merge_stack);
        let mut local = core::mem::take(&mut self.scratch_merge_local);
        let mut slots = core::mem::take(&mut self.scratch_hash_slots);
        stack.clear();
        stack.push(MergeTask::Target(root_target, 0, true, is_direct_map));
        let mut pending_targets = 1usize;
        let (max_merge_depth, saved_exp, saved_active) = (
            self.limits.max_alias_depth.max(1),
            self.expanding.len(),
            self.active_containers.len(),
        );
        let tree = self.backend.tree();
        let res: Result<(), EE> = (|| {
            while let Some(task) = stack.pop() {
                match task {
                    MergeTask::PopAlias => {
                        self.expanding.pop();
                    }
                    MergeTask::PopContainer => {
                        self.active_containers.pop();
                    }
                    MergeTask::Target(target, mdepth, allow_seq, inline_direct) => {
                        pending_targets -= 1;
                        let kind = B::node_kind(tree, target)?;
                        if matches!(kind, ProjKind::Alias) {
                            let (_, anchor) = self.lookup_anchor_at(target)?;
                            self.push_alias_target(anchor)?;
                            if mdepth > max_merge_depth {
                                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                            }
                            self.charge_expansion_node(0)?;
                            stack.push(MergeTask::PopAlias);
                            stack.push(MergeTask::Target(anchor, mdepth, allow_seq, false));
                            pending_targets += 1;
                            continue;
                        }
                        if mdepth > max_merge_depth {
                            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                        }
                        self.charge_expansion_node(0)?;
                        match kind {
                            ProjKind::Alias => unreachable!(),
                            ProjKind::Map => {
                                self.resolve_tag(target)?;
                                local.clear();
                                self.active_containers.push(target);
                                stack.push(MergeTask::PopContainer);
                                let nested_mark = stack.len();
                                for idx in 0..B::map_len(tree, target) {
                                    let Some(item) = B::map_entry_at(tree, target, idx)? else {
                                        continue;
                                    };
                                    self.charge_expansion_node(0)?;
                                    match item {
                                        RawMapEntry::Entry { entry, key, val } => {
                                            let (rk, prepared) =
                                                self.resolve_key_prepared(key, true)?;
                                            local.push(MapEntry {
                                                entry,
                                                val,
                                                rk: Some(rk),
                                                prepared: Some(prepared),
                                                keep: true,
                                                inline_direct,
                                            });
                                        }
                                        RawMapEntry::Merge(mv) => {
                                            stack.push(MergeTask::Target(
                                                mv,
                                                mdepth + 1,
                                                true,
                                                inline_direct,
                                            ));
                                            pending_targets += 1;
                                        }
                                    }
                                }
                                stack[nested_mark..].reverse();
                                let seed = self.hash_seed;
                                if let Err(dup_nid) =
                                    dedup_entries(&mut local, self.dup_policy, seed, &mut slots)
                                {
                                    self.dup_entry = Some(dup_nid);
                                    return Err(EE::SyntaxError);
                                }
                                let mut skipped_vals: Vec<u32> = Vec::new();
                                {
                                    let (direct_keys, merged_seen) =
                                        self.merge_frames.last_mut().ok_or(EE::InvalidTarget)?;
                                    if self.dup_policy == DuplicateKeyPolicy::All {
                                        let out_start = out.len();
                                        for entry in local.drain(..) {
                                            let Some(rk) = entry.rk.as_ref() else {
                                                continue;
                                            };
                                            if direct_keys.contains(rk, seed)
                                                || merged_seen.contains(rk, seed)
                                            {
                                                if inline_direct {
                                                    skipped_vals.push(entry.val);
                                                }
                                                continue;
                                            }
                                            out.push(entry);
                                        }
                                        for entry in &mut out[out_start..] {
                                            if let Some(rk) = entry.rk.take() {
                                                merged_seen.insert(rk, seed);
                                            }
                                        }
                                    } else {
                                        for mut entry in local.drain(..) {
                                            if !entry.keep {
                                                if inline_direct {
                                                    skipped_vals.push(entry.val);
                                                }
                                                continue;
                                            }
                                            let Some(rk) = entry.rk.take() else {
                                                continue;
                                            };
                                            if direct_keys.contains(&rk, seed)
                                                || !merged_seen.insert(rk, seed)
                                            {
                                                if inline_direct {
                                                    skipped_vals.push(entry.val);
                                                }
                                                continue;
                                            }
                                            out.push(entry);
                                        }
                                    }
                                }
                                for val in skipped_vals {
                                    self.validate_subtree_tags_and_aliases(val, false)?;
                                }
                            }
                            ProjKind::Seq => {
                                if !allow_seq {
                                    return Err(EE::SyntaxError);
                                }
                                self.resolve_tag(target)?;
                                if B::seq_items_exceed(
                                    tree,
                                    target,
                                    self.remaining_expansion_nodes()
                                        .saturating_sub(pending_targets),
                                ) {
                                    return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                                }
                                self.active_containers.push(target);
                                stack.push(MergeTask::PopContainer);
                                let mark = stack.len();
                                for idx in 0..B::seq_len(tree, target) {
                                    let Some((vn, _)) = B::seq_item_at(tree, target, idx) else {
                                        continue;
                                    };
                                    let elem = vn.ok_or(EE::InvalidTarget)?;
                                    if !matches!(
                                        B::node_kind(tree, elem)?,
                                        ProjKind::Alias | ProjKind::Map
                                    ) {
                                        return Err(EE::SyntaxError);
                                    }
                                    stack.push(MergeTask::Target(
                                        elem,
                                        mdepth + 1,
                                        false,
                                        inline_direct,
                                    ));
                                    pending_targets += 1;
                                }
                                stack[mark..].reverse();
                            }
                            ProjKind::Scalar => return Err(EE::SyntaxError),
                        }
                    }
                }
            }
            Ok(())
        })();
        self.expanding.truncate(saved_exp);
        self.active_containers.truncate(saved_active);
        stack.clear();
        local.clear();
        (
            self.scratch_merge_stack,
            self.scratch_merge_local,
            self.scratch_hash_slots,
        ) = (stack, local, slots);
        res
    }

    #[cfg(feature = "cst")]
    fn run(mut self) -> Result<(S, B), EE> {
        self.run_in_place()?;
        Ok((self.sink, self.backend))
    }

    fn run_in_place(&mut self) -> Result<(), EE> {
        let root = self.backend.root_node()?;
        let tree = self.backend.tree();
        let mut stack: Vec<EmitTask<'a, B::ScalarMeta>> = Vec::with_capacity(64);
        stack.push(EmitTask::Node(root, ProvCtx::Direct));
        while let Some(task) = stack.pop() {
            match task {
                EmitTask::PopAlias => {
                    self.expanding.pop();
                }
                EmitTask::PopMergeFrame => {
                    self.merge_frames.pop();
                }
                EmitTask::TokenComments(nid) => self.backend.on_token_comments(nid),
                EmitTask::CloseContainer(close_off, kind) => {
                    let close = self.sink.on_close(self.regs, close_off, kind);
                    self.check_act(close)?;
                    self.active_containers.pop();
                    self.depth -= 1;
                }
                EmitTask::ExpandMerge(target_map, mv, ctx) => {
                    let mut merge_out = core::mem::take(&mut self.scratch_merge_out);
                    merge_out.clear();
                    let res =
                        self.collect_merge_entries(mv, ctx.is_inline_unvisited(), &mut merge_out);
                    if res.is_ok() {
                        let mark = stack.len();
                        for entry in merge_out.drain(..) {
                            let Some(prepared) = entry.prepared else {
                                continue;
                            };
                            let inh = match (ctx, entry.inline_direct) {
                                (ProvCtx::Direct, true) => {
                                    ProvCtx::InlineInherited(target_map, entry.entry)
                                }
                                (ProvCtx::Direct, false) => {
                                    ProvCtx::Inherited(target_map, entry.entry)
                                }
                                (ProvCtx::InlineInherited(m, s), false) => ProvCtx::Inherited(m, s),
                                (other, _) => other,
                            };
                            Self::push_prepared_entry(&mut stack, None, prepared, entry.val, inh);
                        }
                        stack[mark..].reverse();
                    }
                    merge_out.clear();
                    self.scratch_merge_out = merge_out;
                    res?;
                }
                EmitTask::PreparedKey(cn, prepared, ctx) => {
                    if B::HAS_FACTS {
                        if let Some(nid) = cn {
                            self.backend.on_token_comments(nid);
                        }
                        prepared.alias.replay_visits(&mut self.backend);
                    }
                    let key_ctx = prepared.alias.resolve_ctx(ctx);
                    match prepared.body {
                        PreparedKeyBody::Scalar(key) => {
                            self.emit_prepared_scalar(key, NR::Key, key_ctx)?;
                        }
                        PreparedKeyBody::Complex(nid, repr) => {
                            self.emit_complex_key(nid, &repr, key_ctx)?;
                        }
                    }
                }
                EmitTask::Node(nid, ctx) => {
                    if !matches!(ctx, ProvCtx::Direct) {
                        self.charge_expansion_node(0)?;
                    }
                    match B::node_kind(tree, nid)? {
                        ProjKind::Scalar => {
                            let sc = self.prepare_scalar(nid, !matches!(ctx, ProvCtx::Direct))?;
                            self.emit_prepared_scalar(sc, NR::Value, ctx)?;
                        }
                        ProjKind::Alias => {
                            let (name, target) = self.lookup_anchor_at(nid)?;
                            let name_len = name.len();
                            self.push_alias_target(target)?;
                            self.backend.on_alias_visit(nid, name_len);
                            stack.push(EmitTask::PopAlias);
                            let next_ctx = match ctx {
                                ProvCtx::Direct => ProvCtx::Alias(nid, target),
                                ProvCtx::InlineInherited(m, s) => ProvCtx::Inherited(m, s),
                                other => other,
                            };
                            stack.push(EmitTask::Node(target, next_ctx));
                        }
                        ProjKind::Seq => {
                            self.enter_depth()?;
                            self.resolve_tag(nid)?;
                            let (lo, close_off) = self.backend.on_container_header(nid, ctx)?;
                            self.emit_open(nid, lo, NK::Array, ctx)?;
                            self.active_containers.push(nid);
                            stack.push(EmitTask::CloseContainer(close_off, NK::Array));
                            for i in (0..B::seq_len(tree, nid)).rev() {
                                if let Some((vn, item_nid)) = B::seq_item_at(tree, nid, i) {
                                    if let Some(v) = vn {
                                        stack.push(EmitTask::Node(v, ctx));
                                    }
                                    if B::HAS_FACTS {
                                        stack.push(EmitTask::TokenComments(item_nid));
                                    }
                                }
                            }
                        }
                        ProjKind::Map => {
                            self.enter_depth()?;
                            self.push_mapping_tasks(nid, ctx, &mut stack)?;
                        }
                    }
                }
            }
        }
        self.sink.finish_regs(self.regs);
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Lossless CST backend (`CstBackend`)
// ---------------------------------------------------------------------------

#[cfg(feature = "cst")]
struct CstBackend<'a> {
    tree: &'a CstTree,
    root_val: NodeId,
    facts: TreeFacts,
    prov: Vec<TapeProvenance>,
    anchor_timeline: Option<AnchorTimeline<'a>>,
    tag_handles: BTreeMap<&'a str, &'a str>,
}

#[cfg(feature = "cst")]
impl<'a> CstBackend<'a> {
    #[inline]
    fn next_idx(&self) -> u32 {
        self.prov.len() as u32
    }

    fn make_prov(nid: u32, ctx: ProvCtx) -> Result<TapeProvenance, EE> {
        Ok(match ctx {
            ProvCtx::Direct => TapeProvenance::Direct(ChildId::node(NodeId(nid))?),
            ProvCtx::Alias(site, anchor) => TapeProvenance::YamlAlias {
                alias_site: NodeId(site),
                anchor_node: NodeId(anchor),
            },
            ProvCtx::Inherited(map, src) | ProvCtx::InlineInherited(map, src) => {
                TapeProvenance::YamlInherited {
                    target_map: NodeId(map),
                    source_node: NodeId(src),
                }
            }
        })
    }

    #[inline]
    fn record_token_comments(&mut self, tid: TokenId, tape_idx: u32) {
        record_token_comments_to_facts(self.tree, &mut self.facts, tid, tape_idx);
    }

    fn record_child_token_comments(&mut self, nid: NodeId, tape_idx: u32) {
        for &c in self.tree.children_of(nid) {
            if let Some(tid) = c.as_token() {
                self.record_token_comments(tid, tape_idx);
            }
        }
    }

    fn token_subspan(&mut self, tid: TokenId, rel: usize, len: usize) -> Option<FactSpan> {
        let tok = self.tree.token(tid)?;
        let slice = self.tree.token_bytes(tid).get(rel..rel + len)?;
        if tok.span.is_synth() {
            self.facts.push_arena(slice)
        } else {
            Some(FactSpan::source(
                u64::from(tok.span.offset()) + rel as u64,
                len as u32,
            ))
        }
    }

    fn push_tok_fact(
        &mut self,
        tid: TokenId,
        rel: usize,
        len: usize,
        tape_idx: u32,
        fk: fn(FactSpan) -> FK,
    ) {
        if let Some(span) = self.token_subspan(tid, rel, len) {
            self.facts.push(tape_idx, fk(span));
        }
        self.record_token_comments(tid, tape_idx);
    }

    fn record_decorations(&mut self, nid: NodeId, tape_idx: u32, is_direct: bool) {
        if is_direct && let Some(at) = node_anchor_token(self.tree, nid) {
            let raw = self.tree.token_bytes(at);
            let name = raw.strip_prefix(b"&").unwrap_or(raw);
            self.push_tok_fact(
                at,
                raw.len() - name.len(),
                name.len(),
                tape_idx,
                FK::YamlAnchor,
            );
        }
        if let Some(tt) = node_tag_token(self.tree, nid) {
            self.push_tok_fact(
                tt,
                0,
                self.tree.token_bytes(tt).len(),
                tape_idx,
                FK::YamlTag,
            );
        }
    }
}

#[cfg(feature = "cst")]
impl<'a> YamlBackend<'a> for CstBackend<'a> {
    type Tree = &'a CstTree;
    type ScalarMeta = (TokenId, bool, Option<(usize, usize)>);
    const HAS_FACTS: bool = true;

    #[inline]
    fn tree(&self) -> Self::Tree {
        self.tree
    }
    #[inline]
    fn hash_seed(&self) -> u64 {
        mix64(self.tree.index_seed() ^ (self.tree.source().len() as u64))
    }
    #[inline]
    fn root_node(&self) -> Result<u32, EE> {
        Ok(self.root_val.0)
    }
    #[inline]
    fn tag_handles(&self) -> &BTreeMap<&'a str, &'a str> {
        &self.tag_handles
    }

    fn node_kind(tree: Self::Tree, nid: u32) -> Result<ProjKind, EE> {
        match tree.kind_of(NodeId(nid)).ok_or(EE::InvalidTarget)? {
            SK::SCALAR => Ok(ProjKind::Scalar),
            SK::YAML_ALIAS => Ok(ProjKind::Alias),
            SK::SEQUENCE => Ok(ProjKind::Seq),
            SK::MAPPING => Ok(ProjKind::Map),
            _ => Err(EE::InvalidTarget),
        }
    }

    #[inline]
    fn alias_name_bytes(tree: Self::Tree, nid: u32) -> Result<&'a [u8], EE> {
        let _ = tree.first_token(NodeId(nid)).ok_or(EE::InvalidTarget)?;
        alias_bytes(tree, NodeId(nid)).ok_or(EE::SyntaxError)
    }

    fn tag_str(tree: Self::Tree, nid: u32) -> Result<Option<&'a str>, EE> {
        let Some(tt) = node_tag_token(tree, NodeId(nid)) else {
            return Ok(None);
        };
        core::str::from_utf8(tree.token_bytes(tt))
            .map(Some)
            .map_err(|_| EE::SyntaxError)
    }

    fn scalar_parts(
        tree: Self::Tree,
        nid: u32,
    ) -> Result<RawScalarParts<'a, Self::ScalarMeta>, EE> {
        let n = NodeId(nid);
        let (_, tid) = scalar_payload_token(tree, n).ok_or(EE::InvalidTarget)?;
        let tok = *tree.token(tid).ok_or(EE::InvalidTarget)?;
        let raw = tree.token_bytes(tid);
        let style = token_style(tree, tid);
        let parent_indent = if matches!(style, YSS::Literal | YSS::Folded) {
            let p = tree.parent_of(n);
            if tree.is_kind(p, SK::YAML_DOCUMENT) {
                0
            } else {
                node_base_indent_col(tree, p)
            }
        } else {
            0
        };
        Ok((
            u64::from(tok.span.offset()),
            raw,
            style,
            parent_indent,
            (tid, tok.span.is_synth(), None),
        ))
    }

    #[inline]
    fn is_synth(meta: &Self::ScalarMeta) -> bool {
        meta.1
    }
    #[inline]
    fn set_header_comment(meta: &mut Self::ScalarMeta, hc: Option<(usize, usize)>) {
        meta.2 = hc;
    }

    #[inline]
    fn map_len(tree: Self::Tree, nid: u32) -> usize {
        tree.children_of(NodeId(nid)).len()
    }

    fn map_entry_at(tree: Self::Tree, nid: u32, idx: usize) -> Result<Option<RawMapEntry>, EE> {
        let Some(en) = tree.children_of(NodeId(nid))[idx].as_node() else {
            return Ok(None);
        };
        match tree.kind_of(en) {
            Some(SK::YAML_MERGE_KEY) => Ok(Some(RawMapEntry::Merge(
                entry_value_node(tree, en).ok_or(EE::InvalidTarget)?.0,
            ))),
            Some(SK::ENTRY) => Ok(Some(RawMapEntry::Entry {
                entry: en.0,
                key: entry_key_node(tree, en).ok_or(EE::InvalidTarget)?.0,
                val: entry_value_node(tree, en).ok_or(EE::InvalidTarget)?.0,
            })),
            _ => Ok(None),
        }
    }

    #[inline]
    fn seq_len(tree: Self::Tree, nid: u32) -> usize {
        tree.children_of(NodeId(nid)).len()
    }

    fn seq_items_exceed(tree: Self::Tree, nid: u32, max_items: usize) -> bool {
        let children = tree.children_of(NodeId(nid));
        if children.len() <= max_items {
            return false;
        }
        let mut count = 0usize;
        for c in children {
            if c.as_node().is_some_and(|n| tree.is_kind(n, SK::ITEM)) {
                count += 1;
                if count > max_items {
                    return true;
                }
            }
        }
        false
    }

    fn seq_item_at(tree: Self::Tree, nid: u32, idx: usize) -> Option<(Option<u32>, u32)> {
        let item = tree.children_of(NodeId(nid))[idx]
            .as_node()
            .filter(|&n| tree.is_kind(n, SK::ITEM))?;
        Some((entry_value_node(tree, item).map(|v| v.0), item.0))
    }

    fn canonical_complex_key(
        tree: Self::Tree,
        nid: u32,
        max_bytes: Option<usize>,
    ) -> Result<Cow<'a, [u8]>, EE> {
        let n = NodeId(nid);
        let push_checked = |out: &mut Vec<u8>, bytes: &[u8]| -> Result<(), EE> {
            if let Some(cap) = max_bytes
                && out.len().saturating_add(bytes.len()) > cap
            {
                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
            }
            out.extend_from_slice(bytes);
            Ok(())
        };
        let mut out = Vec::new();
        let mut pending_trail: Option<TokenId> = None;
        let mut stack: Vec<ChildId> = tree
            .children_of(n)
            .iter()
            .rev()
            .copied()
            .filter(|cid| {
                !cid.as_token().is_some_and(|tid| {
                    matches!(
                        tree.token(tid).map(|t| t.token_kind()),
                        Some(TK::ANCHOR | TK::TAG)
                    )
                })
            })
            .collect();
        while let Some(cid) = stack.pop() {
            if let Some(tid) = cid.as_token() {
                if let Some(prev) = pending_trail {
                    for &p in tree.trailing_trivia(prev) {
                        push_checked(&mut out, tree.trivia_bytes(p))?;
                    }
                    for &p in tree.leading_trivia(tid) {
                        push_checked(&mut out, tree.trivia_bytes(p))?;
                    }
                }
                push_checked(&mut out, tree.token_bytes(tid))?;
                pending_trail = Some(tid);
            } else if let Some(cn) = cid.as_node() {
                stack.extend(tree.children_of(cn).iter().rev().copied());
            }
        }
        Ok(Cow::Owned(
            core::str::from_utf8(&out)
                .map_err(|_| EE::SyntaxError)?
                .trim()
                .as_bytes()
                .to_vec(),
        ))
    }

    fn alias_direct_pos(&mut self, alias_nid: u32) -> u32 {
        let (tree, root_val) = (self.tree, self.root_val);
        let tl = self.anchor_timeline.get_or_insert_with(|| {
            let mut preorder = vec![u32::MAX; tree.nodes().len()];
            let mut by_name: BTreeMap<&'a [u8], Vec<(u32, u32)>> = BTreeMap::new();
            let mut seq = 0u32;
            super::anchors::walk_preorder(tree, vec![root_val], |nid| {
                let p = seq;
                seq = seq.saturating_add(1);
                if let Some(slot) = preorder.get_mut(nid.0 as usize) {
                    *slot = p;
                }
                if let Some(name) = anchor_bytes(tree, nid) {
                    by_name.entry(name).or_default().push((p, nid.0));
                }
                true
            });
            AnchorTimeline { preorder, by_name }
        });
        tl.preorder.get(alias_nid as usize).copied().unwrap_or(0)
    }

    #[inline]
    fn timeline(&self) -> Option<&AnchorTimeline<'a>> {
        self.anchor_timeline.as_ref()
    }

    fn on_push_prov(&mut self, nid: u32, ctx: ProvCtx) -> Result<(), EE> {
        self.prov.push(Self::make_prov(nid, ctx)?);
        Ok(())
    }

    fn on_container_header(&mut self, nid: u32, ctx: ProvCtx) -> Result<(u64, u64), EE> {
        let (n, tape_idx) = (NodeId(nid), self.next_idx());
        let flow = self
            .tree
            .node(n)
            .ok_or(EE::InvalidTarget)?
            .has_flag(NF::FLOW);
        self.record_decorations(n, tape_idx, matches!(ctx, ProvCtx::Direct));
        self.facts
            .push(tape_idx, FK::Style(if flow { FS::Flow } else { FS::Block }));
        for &c in self.tree.children_of(n) {
            if let Some(tid) = c
                .as_token()
                .filter(|&t| self.tree.is_tok_kind(t, TK::PUNCT))
            {
                self.record_token_comments(tid, tape_idx);
            }
        }
        let lo = self
            .tree
            .first_token(n)
            .and_then(|t| self.tree.token(t))
            .map_or(0, |t| u64::from(t.span.offset()));
        let close_off = self
            .tree
            .last_token(n)
            .and_then(|t| self.tree.token(t))
            .map_or(lo, |t| t.span.end() as u64);
        Ok((lo, close_off))
    }

    fn on_scalar_emit(
        &mut self,
        sc: &PreparedScalar<'a, Self::ScalarMeta>,
        ctx: ProvCtx,
    ) -> Result<(), EE> {
        let ((tid, _, header_comment), tape_idx) = (sc.meta, self.next_idx());
        self.record_decorations(NodeId(sc.nid), tape_idx, matches!(ctx, ProvCtx::Direct));
        self.record_token_comments(tid, tape_idx);
        if let Some((lo, hi)) = header_comment
            && let Some(span) = self.token_subspan(tid, lo, hi - lo)
        {
            self.facts.push(tape_idx, FK::Comment(span));
        }
        if let Some(st) = match sc.style {
            YSS::Single => Some(FS::Single),
            YSS::Double => Some(FS::Double),
            YSS::Literal => Some(FS::Literal),
            YSS::Folded => Some(FS::Folded),
            YSS::Plain => None,
        } {
            self.facts.push(tape_idx, FK::Style(st));
        }
        if let YSV::Int(_, nst) = sc.val {
            match nst {
                YamlNumStyle::Hex => self.facts.push(tape_idx, FK::Style(FS::Hex)),
                YamlNumStyle::Octal => self.facts.push(tape_idx, FK::Style(FS::Octal)),
                YamlNumStyle::Decimal => {}
            }
        }
        self.prov.push(Self::make_prov(sc.nid, ctx)?);
        Ok(())
    }

    fn on_alias_visit(&mut self, alias_nid: u32, name_len: usize) {
        if let Some(tid) = self.tree.first_token(NodeId(alias_nid)) {
            self.push_tok_fact(tid, 1, name_len, self.next_idx(), FK::YamlAlias);
        }
    }

    fn on_token_comments(&mut self, nid: u32) {
        self.record_child_token_comments(NodeId(nid), self.next_idx());
    }
}

// ---------------------------------------------------------------------------
// Zero-CST YAML fast path (`TapePolicy` + `FastDoc` + `FastBackend`)
// ---------------------------------------------------------------------------

const MERGE_KEY_BIT: u32 = 1u32 << 31;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum FastKind {
    EmptyNull,
    Plain,
    Single,
    Double,
    Literal,
    Folded,
    Alias,
    Seq,
    Map,
}

impl FastKind {
    #[inline(always)]
    const fn scalar_style(self) -> Option<YSS> {
        match self {
            Self::EmptyNull | Self::Plain => Some(YSS::Plain),
            Self::Single => Some(YSS::Single),
            Self::Double => Some(YSS::Double),
            Self::Literal => Some(YSS::Literal),
            Self::Folded => Some(YSS::Folded),
            Self::Alias | Self::Seq | Self::Map => None,
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct FastNode {
    kind: FastKind,
    aux: u16,
    start: u32,
    end: u32,
    child_start: u32,
    child_len: u32,
    prop_idx: u32,
}

#[derive(Debug, Clone, Copy)]
struct FastProp {
    anchor: Option<(u32, u32)>,
    tag: Option<(u32, u32)>,
}

struct FastDoc<'a> {
    src: &'a [u8],
    nodes: Vec<FastNode>,
    children: Vec<u32>,
    props: Vec<FastProp>,
    pending_children: Vec<u32>,
    open_containers: Vec<(u32, usize)>,
    tag_handles: BTreeMap<&'a str, &'a str>,
}

impl<'a> FastDoc<'a> {
    fn new(src: &'a [u8]) -> Self {
        let cap = (src.len() >> 4).clamp(16, 4096);
        Self {
            src,
            nodes: Vec::with_capacity(cap),
            children: Vec::with_capacity(cap),
            props: Vec::new(),
            pending_children: Vec::with_capacity(64),
            open_containers: Vec::with_capacity(32),
            tag_handles: BTreeMap::new(),
        }
    }

    fn clear(&mut self) {
        self.nodes.clear();
        self.children.clear();
        self.props.clear();
        self.pending_children.clear();
        self.open_containers.clear();
        self.tag_handles.clear();
    }

    #[inline(always)]
    fn push_props(&mut self, p: FastProps) -> Result<u32, EE> {
        if p.anchor.is_none() && p.tag.is_none() {
            return Ok(u32::MAX);
        }
        let idx = u32::try_from(self.props.len())
            .map_err(|_| EE::Limit(CstLimitError::NodeLimitExceeded))?;
        self.props.push(FastProp {
            anchor: p.anchor,
            tag: p.tag,
        });
        Ok(idx)
    }

    #[inline(always)]
    fn push_node(&mut self, node: FastNode) -> Result<u32, EE> {
        let len = self.nodes.len();
        if len >= MERGE_KEY_BIT as usize {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        let id = len as u32;
        self.nodes.push(node);
        self.pending_children.push(id);
        Ok(id)
    }

    #[inline(always)]
    fn anchor_bytes(&self, node: &FastNode) -> Option<&'a [u8]> {
        let (s, e) = self.props.get(node.prop_idx as usize)?.anchor?;
        let raw = &self.src[s as usize..e as usize];
        Some(raw.strip_prefix(b"&").unwrap_or(raw))
    }

    #[inline(always)]
    fn tag_str(&self, node: &FastNode) -> Result<Option<&'a str>, EE> {
        let Some((s, e)) = self.props.get(node.prop_idx as usize).and_then(|p| p.tag) else {
            return Ok(None);
        };
        core::str::from_utf8(&self.src[s as usize..e as usize])
            .map(Some)
            .map_err(|_| EE::SyntaxError)
    }

    #[inline(always)]
    fn root_close(&self) -> u64 {
        self.nodes
            .first()
            .map_or(self.src.len() as u64, |n| u64::from(n.end))
    }
}

struct FastDocSink<'a, 'f> {
    doc: FastDoc<'a>,
    max_tag_handles: usize,
    max_tag_prefix_bytes: usize,
    allow_aliases: bool,
    on_doc: &'f mut dyn FnMut(&FastDoc<'a>) -> Result<bool, EE>,
}

struct TapePolicy<'a, 'f>(core::marker::PhantomData<(&'a [u8], &'f mut ())>);

impl<'a: 'f, 'f> YamlModePolicy for TapePolicy<'a, 'f> {
    const COLLECT_TRIVIA: bool = false;
    const DEPTH_ERR: CstLimitError = CstLimitError::DepthExceeded;
    type Sink = FastDocSink<'a, 'f>;
    type NodeRef = u32;
    super::parse::impl_fast_props_policy!();

    #[inline(always)]
    fn src(s: &Self::Sink) -> &[u8] {
        s.doc.src
    }
    #[inline(always)]
    fn tag_limits(s: &Self::Sink) -> (usize, usize) {
        (s.max_tag_handles, s.max_tag_prefix_bytes)
    }
    #[inline(always)]
    fn start_doc(s: &mut Self::Sink) -> Result<(), EE> {
        s.doc.clear();
        Ok(())
    }
    fn finish_doc(s: &mut Self::Sink) -> Result<bool, EE> {
        (s.on_doc)(&s.doc)
    }
    fn on_directive(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        record_fast_tag_directive(
            s.doc.src,
            start,
            end,
            &mut s.doc.tag_handles,
            s.max_tag_handles,
            s.max_tag_prefix_bytes,
        )
    }
    fn start_container(
        s: &mut Self::Sink,
        kind: SK,
        _: bool,
        _: u32,
        open_pos: usize,
        props: Self::Props,
    ) -> Result<Self::NodeRef, EE> {
        let start = props.first_start.unwrap_or(open_pos as u32);
        let prop_idx = s.doc.push_props(props)?;
        let fkind = if kind == SK::SEQUENCE {
            FastKind::Seq
        } else {
            FastKind::Map
        };
        let nid = s.doc.push_node(FastNode {
            kind: fkind,
            aux: 0,
            start,
            end: start,
            child_start: 0,
            child_len: 0,
            prop_idx,
        })?;
        let mark = s.doc.pending_children.len();
        s.doc.open_containers.push((nid, mark));
        Ok(nid)
    }
    fn finish_container(s: &mut Self::Sink, end_pos: usize) -> Result<(), EE> {
        let (nid, mark) = s.doc.open_containers.pop().ok_or(EE::InvalidTarget)?;
        let child_start = u32::try_from(s.doc.children.len())
            .map_err(|_| EE::Limit(CstLimitError::ChildLimitExceeded))?;
        s.doc
            .children
            .extend_from_slice(&s.doc.pending_children[mark..]);
        s.doc.pending_children.truncate(mark);
        let child_len = u32::try_from(s.doc.children.len() - child_start as usize)
            .map_err(|_| EE::Limit(CstLimitError::ChildLimitExceeded))?;
        let node = &mut s.doc.nodes[nid as usize];
        node.end = end_pos as u32;
        node.child_start = child_start;
        node.child_len = child_len;
        Ok(())
    }
    #[inline(always)]
    fn start_entry(_: &mut Self::Sink, _: bool) -> Result<Self::NodeRef, EE> {
        Ok(0)
    }
    #[inline(always)]
    fn mark_merge_key(s: &mut Self::Sink, _: u32, _: u32, _: bool) {
        if let Some(last) = s.doc.pending_children.last_mut() {
            *last |= MERGE_KEY_BIT;
        }
    }
    fn on_empty_null(
        s: &mut Self::Sink,
        props: Self::Props,
        pos: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        let prop_idx = s.doc.push_props(props)?;
        let _ = s.doc.push_node(FastNode {
            kind: FastKind::EmptyNull,
            aux: 0,
            start: pos as u32,
            end: pos as u32,
            child_start: u32::MAX,
            child_len: 0,
            prop_idx,
        })?;
        Ok(())
    }
    fn on_alias(
        s: &mut Self::Sink,
        _: bool,
        start: usize,
        end: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if !s.allow_aliases {
            return Err(EE::SyntaxError);
        }
        let _ = s.doc.push_node(FastNode {
            kind: FastKind::Alias,
            aux: 0,
            start: start as u32,
            end: end as u32,
            child_start: u32::MAX,
            child_len: 0,
            prop_idx: u32::MAX,
        })?;
        Ok(())
    }
    fn on_scalar(
        s: &mut Self::Sink,
        _: bool,
        _: TK,
        flags: u8,
        parent_indent: usize,
        start: usize,
        end: usize,
        props: Self::Props,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        let prop_idx = s.doc.push_props(props)?;
        let fkind = if (flags & TF::SINGLE_QUOTED) != 0 {
            FastKind::Single
        } else if (flags & TF::DOUBLE_QUOTED) != 0 {
            FastKind::Double
        } else if (flags & TF::BLOCK_SCALAR) != 0 {
            if s.doc.src.get(start) == Some(&b'>') {
                FastKind::Folded
            } else {
                FastKind::Literal
            }
        } else {
            FastKind::Plain
        };
        let _ = s.doc.push_node(FastNode {
            kind: fkind,
            aux: parent_indent.min(u16::MAX as usize) as u16,
            start: start as u32,
            end: end as u32,
            child_start: u32::MAX,
            child_len: 0,
            prop_idx,
        })?;
        Ok(())
    }
}

struct FastBackend<'a, 'd> {
    doc: &'d FastDoc<'a>,
    anchor_timeline: Option<AnchorTimeline<'a>>,
    seed: u64,
}

impl<'a, 'd> FastBackend<'a, 'd> {
    #[inline(always)]
    const fn new(doc: &'d FastDoc<'a>, seed: u64) -> Self {
        Self {
            doc,
            anchor_timeline: None,
            seed,
        }
    }
}

impl<'a, 'd> YamlBackend<'a> for FastBackend<'a, 'd> {
    type Tree = &'d FastDoc<'a>;
    type ScalarMeta = ();
    const DEPTH_ERR: CstLimitError = CstLimitError::DepthExceeded;

    #[inline(always)]
    fn tree(&self) -> Self::Tree {
        self.doc
    }
    #[inline(always)]
    fn hash_seed(&self) -> u64 {
        mix64(self.seed ^ (self.doc.src.len() as u64))
    }
    #[inline(always)]
    fn root_node(&self) -> Result<u32, EE> {
        (!self.doc.nodes.is_empty())
            .then_some(0)
            .ok_or(EE::InvalidTarget)
    }
    #[inline(always)]
    fn tag_handles(&self) -> &BTreeMap<&'a str, &'a str> {
        &self.doc.tag_handles
    }
    #[inline(always)]
    fn node_kind(doc: Self::Tree, nid: u32) -> Result<ProjKind, EE> {
        Ok(match doc.nodes[nid as usize].kind {
            FastKind::Alias => ProjKind::Alias,
            FastKind::Seq => ProjKind::Seq,
            FastKind::Map => ProjKind::Map,
            _ => ProjKind::Scalar,
        })
    }
    #[inline(always)]
    fn alias_name_bytes(doc: Self::Tree, nid: u32) -> Result<&'a [u8], EE> {
        let n = &doc.nodes[nid as usize];
        doc.src[n.start as usize..n.end as usize]
            .strip_prefix(b"*")
            .ok_or(EE::SyntaxError)
    }
    #[inline(always)]
    fn tag_str(doc: Self::Tree, nid: u32) -> Result<Option<&'a str>, EE> {
        doc.tag_str(&doc.nodes[nid as usize])
    }
    #[inline(always)]
    fn scalar_parts(doc: Self::Tree, nid: u32) -> Result<RawScalarParts<'a, ()>, EE> {
        let n = doc.nodes[nid as usize];
        let style = n.kind.scalar_style().ok_or(EE::InvalidTarget)?;
        let raw = if n.kind == FastKind::EmptyNull {
            b""
        } else {
            &doc.src[n.start as usize..n.end as usize]
        };
        let parent_indent = if matches!(n.kind, FastKind::Literal | FastKind::Folded) {
            n.aux as usize
        } else {
            0
        };
        Ok((u64::from(n.start), raw, style, parent_indent, ()))
    }
    #[inline(always)]
    fn map_len(doc: Self::Tree, nid: u32) -> usize {
        (doc.nodes[nid as usize].child_len as usize) >> 1
    }
    #[inline(always)]
    fn map_entry_at(doc: Self::Tree, nid: u32, idx: usize) -> Result<Option<RawMapEntry>, EE> {
        let cs = doc.nodes[nid as usize].child_start as usize + (idx << 1);
        let (raw_k, val) = (doc.children[cs], doc.children[cs + 1]);
        Ok(Some(if (raw_k & MERGE_KEY_BIT) != 0 {
            RawMapEntry::Merge(val)
        } else {
            RawMapEntry::Entry {
                entry: raw_k,
                key: raw_k,
                val,
            }
        }))
    }
    #[inline(always)]
    fn seq_len(doc: Self::Tree, nid: u32) -> usize {
        doc.nodes[nid as usize].child_len as usize
    }
    #[inline(always)]
    fn seq_items_exceed(doc: Self::Tree, nid: u32, max_items: usize) -> bool {
        (doc.nodes[nid as usize].child_len as usize) > max_items
    }
    #[inline(always)]
    fn seq_item_at(doc: Self::Tree, nid: u32, idx: usize) -> Option<(Option<u32>, u32)> {
        let cs = doc.nodes[nid as usize].child_start as usize;
        Some((Some(doc.children[cs + idx]), 0))
    }
    fn canonical_complex_key(
        doc: Self::Tree,
        nid: u32,
        max_bytes: Option<usize>,
    ) -> Result<Cow<'a, [u8]>, EE> {
        let n = doc.nodes[nid as usize];
        let mut slice = &doc.src[n.start as usize..n.end as usize];
        if n.prop_idx != u32::MAX
            && let Some(prop) = doc.props.get(n.prop_idx as usize)
        {
            let prop_end = prop
                .anchor
                .map_or(0, |(_, e)| e)
                .max(prop.tag.map_or(0, |(_, e)| e)) as usize;
            let prop_end = prop_end.clamp(n.start as usize, n.end as usize);
            slice = skip_yaml_ws_comments(&doc.src[prop_end..n.end as usize]);
        }
        if let Some(cap) = max_bytes
            && slice.len() > cap
        {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        Ok(Cow::Borrowed(
            core::str::from_utf8(slice)
                .map_err(|_| EE::SyntaxError)?
                .trim()
                .as_bytes(),
        ))
    }
    fn alias_direct_pos(&mut self, alias_nid: u32) -> u32 {
        let doc = self.doc;
        let _ = self.anchor_timeline.get_or_insert_with(|| {
            let mut by_name: BTreeMap<&'a [u8], Vec<(u32, u32)>> = BTreeMap::new();
            for (i, node) in doc.nodes.iter().enumerate() {
                if let Some(name) = doc.anchor_bytes(node) {
                    by_name.entry(name).or_default().push((i as u32, i as u32));
                }
            }
            AnchorTimeline {
                #[cfg(feature = "cst")]
                preorder: Vec::new(),
                by_name,
            }
        });
        alias_nid
    }
    #[inline(always)]
    fn timeline(&self) -> Option<&AnchorTimeline<'a>> {
        self.anchor_timeline.as_ref()
    }
    #[inline(always)]
    fn on_container_header(&mut self, nid: u32, _: ProvCtx) -> Result<(u64, u64), EE> {
        let n = self.doc.nodes[nid as usize];
        Ok((u64::from(n.start), u64::from(n.end)))
    }
}

fn parse_fast_yaml_docs_offset<'a>(
    src: &'a [u8],
    limits: YamlProjectionLimits,
    mut on_doc: impl FnMut(
        &FastDoc<'a>,
        YamlProjectionLimits,
        &mut StreamBudget,
    ) -> Result<bool, YamlErrorInfo>,
) -> Result<(), YamlErrorInfo> {
    parse_fast_yaml_docs_dyn(src, limits, &mut on_doc)
}

#[inline(never)]
fn parse_fast_yaml_docs_dyn<'a>(
    src: &'a [u8],
    limits: YamlProjectionLimits,
    on_doc: &mut dyn FnMut(
        &FastDoc<'a>,
        YamlProjectionLimits,
        &mut StreamBudget,
    ) -> Result<bool, YamlErrorInfo>,
) -> Result<(), YamlErrorInfo> {
    check_yaml_input_bytes(src).map_err(|err| YamlErrorInfo::syntax(err, 0))?;
    let mut budget = StreamBudget::default();
    let mut proj_err: Option<YamlErrorInfo> = None;
    let mut cb = |doc: &FastDoc<'a>| match on_doc(doc, limits, &mut budget) {
        Ok(cont) => Ok(cont),
        Err(info) => {
            proj_err = Some(info);
            Err(info.err)
        }
    };
    let sink = FastDocSink {
        doc: FastDoc::new(src),
        max_tag_handles: limits.max_tag_handles,
        max_tag_prefix_bytes: limits.max_tag_prefix_bytes,
        allow_aliases: limits.allow_aliases,
        on_doc: &mut cb,
    };
    let parse_res = parse_yaml_with_policy_offset::<TapePolicy<'a, '_>>(sink, limits.max_depth)
        .map(|_| ())
        .map_err(|(err, offset, _)| YamlErrorInfo::syntax(err, offset));
    if let Some(info) = proj_err {
        return Err(info);
    }
    parse_res
}

fn run_fast_projector<'a, 'd, S: DemandSink>(
    doc: &'d FastDoc<'a>,
    sink: S,
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
    budget: &mut StreamBudget,
    seed: u64,
) -> Result<(S, FastBackend<'a, 'd>), YamlErrorInfo> {
    let mut proj = Projector::new(
        FastBackend::new(doc, seed),
        sink,
        dup_policy,
        limits,
        schema,
    );
    proj.expanded_nodes = budget.expanded_nodes;
    proj.expanded_bytes = budget.expanded_bytes;
    proj.expanded_tag_bytes = budget.expanded_tag_bytes;
    let res = proj.run_in_place();
    budget.expanded_nodes = proj.expanded_nodes;
    budget.expanded_bytes = proj.expanded_bytes;
    budget.expanded_tag_bytes = proj.expanded_tag_bytes;
    match res {
        Ok(()) => Ok((proj.sink, proj.backend)),
        Err(err) => {
            if let Some(dup_nid) = proj.dup_entry {
                let off = doc
                    .nodes
                    .get(dup_nid as usize)
                    .map_or(0, |n| n.start as usize);
                Err(YamlErrorInfo::duplicate(off))
            } else {
                Err(YamlErrorInfo::syntax(err, 0))
            }
        }
    }
}

pub(super) fn validate_yaml_docs_fast_with_limits_offset(
    src: &[u8],
    limits: YamlProjectionLimits,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<(), YamlErrorInfo> {
    parse_fast_yaml_docs_offset(src, limits, |doc, limits, budget| {
        let _ = run_fast_projector(
            doc,
            ValidateSink,
            dup_policy,
            limits,
            schema,
            budget,
            DEFAULT_YAML_SEED,
        )?;
        Ok(true)
    })
}

pub(super) fn validate_yaml_refuse_dups_with_limits_offset(
    src: &[u8],
    limits: YamlProjectionLimits,
    schema: YamlSchema,
) -> Result<(), YamlErrorInfo> {
    check_yaml_input_bytes(src).map_err(|err| YamlErrorInfo::syntax(err, 0))?;
    let sink = DirectTapeSink::new_validate(
        src,
        DuplicateKeyPolicy::Refuse,
        schema,
        limits,
        DEFAULT_YAML_SEED,
    );
    match parse_yaml_with_policy_offset::<DirectTapePolicy<'_, '_>>(sink, limits.max_depth) {
        Ok((done, _, _)) if !done.fallback => return Ok(()),
        Ok(_) => {}
        Err((EE::InvalidTarget, _, _)) => {}
        Err((err, offset, done)) => {
            return Err(if done.dup_hit {
                YamlErrorInfo::duplicate(offset)
            } else {
                YamlErrorInfo::syntax(err, offset)
            });
        }
    }
    validate_yaml_docs_fast_with_limits_offset(src, limits, DuplicateKeyPolicy::Refuse, schema)
}

// ---------------------------------------------------------------------------
// Single-pass direct-to-TapeSink fast path (`DirectTapePolicy` + `DirectTapeSink`)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
enum DirectKeyKind {
    Null = 0,
    False = 1,
    True = 2,
    Int = 3,
    String = 4,
}

#[derive(Clone, Copy)]
struct DirectKey<'a> {
    quick: u64,
    bytes: &'a [u8],
}

#[inline(always)]
fn make_direct_key<'a>(kind: DirectKeyKind, bytes: &'a [u8]) -> DirectKey<'a> {
    let pfx: u32 = match bytes.len() {
        0 => 0,
        1 => u32::from(bytes[0]),
        2 => u32::from(u16::from_le_bytes([bytes[0], bytes[1]])),
        3 => u32::from(u16::from_le_bytes([bytes[0], bytes[1]])) | (u32::from(bytes[2]) << 16),
        _ => u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]),
    };
    let quick = u64::from(kind as u8)
        | ((bytes.len().min((1usize << 29) - 1) as u64) << 3)
        | (u64::from(pfx) << 32);
    DirectKey { quick, bytes }
}

#[inline(always)]
fn hash_direct_key(dk: DirectKey<'_>, seed: u64) -> u64 {
    let km = seed ^ (dk.quick & 7).wrapping_mul(0x9E37_79B9_7F4A_7C15);
    if dk.bytes.is_empty() {
        mix64(km)
    } else {
        hash_bytes(dk.bytes, km)
    }
}

#[derive(Clone, Copy)]
struct DirectFrame {
    kind: NK,
    expect_key: bool,
    key_mark: u32,
    slot_mark: u32,
    slot_len: u32,
}

type DirectDocCb<'a, 'f> = &'f mut dyn FnMut(&TreeTape<'a>) -> Result<bool, EE>;

struct DirectTapeSink<'a, 'f> {
    src: &'a [u8],
    tape: Option<TapeSink<'a>>,
    regs: DirectRegs<'a>,
    regs_active: bool,
    validate_only: bool,
    emit_enabled: bool,
    first_only: bool,
    first_tape: Option<TreeTape<'a>>,
    on_doc: Option<DirectDocCb<'a, 'f>>,
    doc_idx: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
    allow_aliases: bool,
    max_tag_handles: usize,
    max_tag_prefix_bytes: usize,
    hash_seed: u64,
    root_end: u64,
    frames: Vec<DirectFrame>,
    keys: Vec<DirectKey<'a>>,
    hash_slots: Vec<u32>,
    fallback: bool,
    dup_hit: bool,
}

impl<'a, 'f> DirectTapeSink<'a, 'f> {
    fn new(
        src: &'a [u8],
        dup_policy: DuplicateKeyPolicy,
        schema: YamlSchema,
        limits: YamlProjectionLimits,
        first_only: bool,
        seed: u64,
        on_doc: Option<DirectDocCb<'a, 'f>>,
    ) -> Self {
        let mut ts = TapeSink::with_capacity(src, (src.len() >> 3).clamp(16, 1 << 20));
        let regs = ts.init_regs();
        Self {
            src,
            tape: Some(ts),
            regs,
            regs_active: false,
            validate_only: false,
            emit_enabled: true,
            first_only,
            first_tape: None,
            on_doc,
            doc_idx: 0,
            dup_policy,
            schema,
            allow_aliases: limits.allow_aliases,
            max_tag_handles: limits.max_tag_handles,
            max_tag_prefix_bytes: limits.max_tag_prefix_bytes,
            hash_seed: mix64(seed ^ (src.len() as u64)),
            root_end: src.len() as u64,
            frames: Vec::with_capacity(16),
            keys: Vec::with_capacity(32),
            hash_slots: Vec::new(),
            fallback: false,
            dup_hit: false,
        }
    }

    fn new_validate(
        src: &'a [u8],
        dup_policy: DuplicateKeyPolicy,
        schema: YamlSchema,
        limits: YamlProjectionLimits,
        seed: u64,
    ) -> Self {
        let mut ts = TapeSink::with_capacity(src, 0);
        let regs = ts.init_regs();
        Self {
            src,
            tape: None,
            regs,
            regs_active: false,
            validate_only: true,
            emit_enabled: false,
            first_only: false,
            first_tape: None,
            on_doc: None,
            doc_idx: 0,
            dup_policy,
            schema,
            allow_aliases: limits.allow_aliases,
            max_tag_handles: limits.max_tag_handles,
            max_tag_prefix_bytes: limits.max_tag_prefix_bytes,
            hash_seed: mix64(seed ^ (src.len() as u64)),
            root_end: src.len() as u64,
            frames: Vec::with_capacity(16),
            keys: Vec::with_capacity(32),
            hash_slots: Vec::new(),
            fallback: false,
            dup_hit: false,
        }
    }

    #[cold]
    #[inline(never)]
    fn bail_fallback(&mut self) -> Result<(), EE> {
        if self.regs_active
            && let Some(ts) = self.tape.as_mut()
        {
            ts.finish_regs(self.regs);
            self.regs_active = false;
        }
        self.fallback = true;
        Err(EE::InvalidTarget)
    }

    #[inline(always)]
    fn check_act(&mut self, (regs, act): (DirectRegs<'a>, SinkAction)) -> Result<(), EE> {
        self.regs = regs;
        if act == SinkAction::Continue {
            return Ok(());
        }
        if let Some(ts) = self.tape.as_mut() {
            ts.finish_regs(regs);
            self.regs_active = false;
        }
        Err(EE::Limit(CstLimitError::NodeLimitExceeded))
    }

    #[inline(always)]
    fn emit_zero_copy(
        &mut self,
        off: u64,
        len: u32,
        kind: NK,
        role: NR,
        fl: u16,
    ) -> Result<(), EE> {
        if !self.emit_enabled {
            return Ok(());
        }
        let act = self
            .tape
            .as_mut()
            .unwrap()
            .on_scalar(self.regs, off, len, kind, role, fl);
        self.check_act(act)
    }

    #[inline(never)]
    fn emit_arena(&mut self, bytes: &[u8], kind: NK, role: NR, fl: u16) -> Result<(), EE> {
        if !self.emit_enabled {
            return Ok(());
        }
        let act = self
            .tape
            .as_mut()
            .unwrap()
            .on_scalar_bytes(self.regs, bytes, kind, role, fl);
        self.check_act(act)
    }

    #[inline(always)]
    fn on_dup(&mut self) -> Result<(), EE> {
        if self.dup_policy == DuplicateKeyPolicy::Refuse {
            self.dup_hit = true;
            Err(EE::SyntaxError)
        } else {
            self.bail_fallback()
        }
    }

    #[inline(always)]
    fn need_key_check(&self, role: NR) -> bool {
        role == NR::Key
            && self.dup_policy != DuplicateKeyPolicy::All
            && (self.emit_enabled || self.dup_policy == DuplicateKeyPolicy::Refuse)
    }

    #[inline(always)]
    fn record_key(&mut self, dk: DirectKey<'a>) -> Result<(), EE> {
        let Some(frame) = self.frames.last_mut() else {
            return Ok(());
        };
        let (base, count) = (
            frame.key_mark as usize,
            self.keys.len() - frame.key_mark as usize,
        );
        if frame.slot_len == 0 && count < SMALL_MAP_DEDUP_THRESHOLD {
            for k in &self.keys[base..] {
                if k.quick == dk.quick && k.bytes == dk.bytes {
                    return self.on_dup();
                }
            }
            self.keys.push(dk);
            return Ok(());
        }
        self.record_key_hashed(dk)
    }

    #[inline(never)]
    fn record_key_hashed(&mut self, dk: DirectKey<'a>) -> Result<(), EE> {
        let frame = self.frames.last_mut().unwrap();
        let (base, count) = (
            frame.key_mark as usize,
            self.keys.len() - frame.key_mark as usize,
        );
        let (sm, mut sl, seed) = (
            frame.slot_mark as usize,
            frame.slot_len as usize,
            self.hash_seed,
        );
        if sl == 0 || count.saturating_mul(2) >= sl {
            sl = count
                .saturating_add(1)
                .saturating_mul(2)
                .next_power_of_two()
                .max(32);
            self.hash_slots.truncate(sm);
            self.hash_slots.resize(sm + sl, u32::MAX);
            frame.slot_len = sl as u32;
            let mask = sl - 1;
            for (rel, &k) in self.keys[base..].iter().enumerate() {
                let mut idx = (hash_direct_key(k, seed) as usize) & mask;
                while self.hash_slots[sm + idx] != u32::MAX {
                    idx = (idx + 1) & mask;
                }
                self.hash_slots[sm + idx] = rel as u32;
            }
        }
        let mask = sl - 1;
        let mut idx = (hash_direct_key(dk, seed) as usize) & mask;
        while self.hash_slots[sm + idx] != u32::MAX {
            let ex = self.keys[base + self.hash_slots[sm + idx] as usize];
            if ex.quick == dk.quick && ex.bytes == dk.bytes {
                return self.on_dup();
            }
            idx = (idx + 1) & mask;
        }
        self.hash_slots[sm + idx] = count as u32;
        self.keys.push(dk);
        Ok(())
    }

    #[inline(always)]
    fn emit_plain_leaf(
        &mut self,
        start: usize,
        len: u32,
        nk: NK,
        dk: DirectKey<'a>,
        role: NR,
        fl: u16,
    ) -> Result<(), EE> {
        if self.need_key_check(role) {
            self.record_key(dk)?;
        }
        self.emit_zero_copy(start as u64, len, nk, role, fl)
    }

    #[inline(always)]
    fn emit_plain_fast(
        &mut self,
        start: usize,
        end: usize,
        role: NR,
        ascii: bool,
    ) -> Result<(), EE> {
        let raw = &self.src[start..end];
        let sfl = if ascii { tape_flags::PURE_ASCII } else { 0 };
        if self.schema == YamlSchema::Failsafe {
            return self.emit_plain_leaf(
                start,
                raw.len() as u32,
                NK::String,
                make_direct_key(DirectKeyKind::String, raw),
                role,
                sfl,
            );
        }
        if self.schema != YamlSchema::Core {
            let val = classify_plain_for_schema(Cow::Borrowed(raw), self.schema);
            return self.emit_classified(start, raw, YSS::Plain, val, role, Some(ascii));
        }
        let Some(&first) = raw.first() else {
            return self.emit_plain_leaf(
                start,
                0,
                NK::Null,
                make_direct_key(DirectKeyKind::Null, b""),
                role,
                0,
            );
        };
        if first.is_ascii_digit() {
            if (raw.len() == 1 || first != b'0') && raw[1..].iter().all(u8::is_ascii_digit) {
                let fl = if raw.len() <= 18 {
                    tape_flags::INT_FAST
                } else {
                    0
                };
                return self.emit_plain_leaf(
                    start,
                    raw.len() as u32,
                    NK::Number,
                    make_direct_key(DirectKeyKind::Int, raw),
                    role,
                    fl,
                );
            }
        } else if !matches!(first, b'+' | b'-' | b'.' | b'~') {
            if !matches!(first, b'n' | b'N' | b't' | b'T' | b'f' | b'F')
                || !matches!(raw.len(), 4 | 5)
            {
                return self.emit_plain_leaf(
                    start,
                    raw.len() as u32,
                    NK::String,
                    make_direct_key(DirectKeyKind::String, raw),
                    role,
                    sfl,
                );
            }
            return match raw {
                b"true" | b"True" | b"TRUE" => self.emit_plain_leaf(
                    start,
                    4,
                    NK::True,
                    make_direct_key(DirectKeyKind::True, b""),
                    role,
                    0,
                ),
                b"false" | b"False" | b"FALSE" => self.emit_plain_leaf(
                    start,
                    5,
                    NK::False,
                    make_direct_key(DirectKeyKind::False, b""),
                    role,
                    0,
                ),
                b"null" | b"Null" | b"NULL" => self.emit_plain_leaf(
                    start,
                    0,
                    NK::Null,
                    make_direct_key(DirectKeyKind::Null, b""),
                    role,
                    0,
                ),
                _ => self.emit_plain_leaf(
                    start,
                    raw.len() as u32,
                    NK::String,
                    make_direct_key(DirectKeyKind::String, raw),
                    role,
                    sfl,
                ),
            };
        }
        self.emit_classified(
            start,
            raw,
            YSS::Plain,
            classify_core_plain(Cow::Borrowed(raw)),
            role,
            Some(ascii),
        )
    }

    fn emit_classified(
        &mut self,
        start: usize,
        raw: &'a [u8],
        style: YSS,
        val: YSV<'a>,
        role: NR,
        known_ascii: Option<bool>,
    ) -> Result<(), EE> {
        let need_key = self.need_key_check(role);
        match val {
            YSV::Null => self.emit_plain_leaf(
                start,
                0,
                NK::Null,
                make_direct_key(DirectKeyKind::Null, b""),
                role,
                0,
            ),
            YSV::Bool(b) => self.emit_plain_leaf(
                start,
                raw.len() as u32,
                if b { NK::True } else { NK::False },
                make_direct_key(
                    if b {
                        DirectKeyKind::True
                    } else {
                        DirectKeyKind::False
                    },
                    b"",
                ),
                role,
                0,
            ),
            YSV::Int(dec, _) => {
                if need_key {
                    let Cow::Borrowed(b) = &dec else {
                        return self.bail_fallback();
                    };
                    self.record_key(make_direct_key(DirectKeyKind::Int, b))?;
                }
                let db = dec.as_ref();
                let fl = if db.strip_prefix(b"-").unwrap_or(db).len() <= 18 {
                    tape_flags::INT_FAST
                } else {
                    0
                };
                if db == raw {
                    self.emit_zero_copy(start as u64, db.len() as u32, NK::Number, role, fl)
                } else {
                    self.emit_arena(db, NK::Number, role, fl)
                }
            }
            YSV::Float(dec) => {
                if need_key {
                    return self.bail_fallback();
                }
                let db = dec.as_ref();
                if db == raw {
                    self.emit_zero_copy(
                        start as u64,
                        db.len() as u32,
                        NK::Number,
                        role,
                        tape_flags::HAS_FRAC_OR_EXP,
                    )
                } else {
                    self.emit_arena(db, NK::Number, role, tape_flags::HAS_FRAC_OR_EXP)
                }
            }
            YSV::NonFinite(f) => {
                if need_key {
                    return self.bail_fallback();
                }
                if !self.emit_enabled {
                    return Ok(());
                }
                let act = self.tape.as_mut().unwrap().on_typed_scalar(
                    self.regs,
                    f.to_bits(),
                    0,
                    NK::Float,
                    role,
                    0,
                );
                self.check_act(act)
            }
            YSV::String(bytes) => {
                if need_key {
                    let Cow::Borrowed(b) = &bytes else {
                        return self.bail_fallback();
                    };
                    self.record_key(make_direct_key(DirectKeyKind::String, b))?;
                }
                let sl = bytes.as_ref();
                let fl = if known_ascii.unwrap_or_else(|| sl.is_ascii()) {
                    tape_flags::PURE_ASCII
                } else {
                    0
                };
                if style == YSS::Plain && sl == raw {
                    self.emit_zero_copy(start as u64, sl.len() as u32, NK::String, role, fl)
                } else {
                    self.emit_arena(sl, NK::String, role, fl)
                }
            }
        }
    }
}

struct DirectTapePolicy<'a, 'f>(core::marker::PhantomData<(&'a [u8], &'f mut ())>);

impl<'a: 'f, 'f> YamlModePolicy for DirectTapePolicy<'a, 'f> {
    const COLLECT_TRIVIA: bool = false;
    const DEPTH_ERR: CstLimitError = CstLimitError::DepthExceeded;
    type Sink = DirectTapeSink<'a, 'f>;
    type NodeRef = ();
    super::parse::impl_fast_props_policy!();

    #[inline(always)]
    fn src(s: &Self::Sink) -> &[u8] {
        s.src
    }
    #[inline(always)]
    fn tag_limits(s: &Self::Sink) -> (usize, usize) {
        (s.max_tag_handles, s.max_tag_prefix_bytes)
    }
    #[inline(always)]
    fn start_doc(s: &mut Self::Sink) -> Result<(), EE> {
        s.frames.clear();
        s.keys.clear();
        s.hash_slots.clear();
        s.root_end = s.src.len() as u64;
        s.emit_enabled = !s.validate_only && (!s.first_only || s.doc_idx == 0);
        if s.emit_enabled
            && let Some(ts) = s.tape.as_mut()
        {
            ts.reset();
            s.regs = ts.init_regs();
            s.regs_active = true;
        }
        Ok(())
    }
    fn finish_doc(s: &mut Self::Sink) -> Result<bool, EE> {
        if s.fallback {
            s.bail_fallback()?;
        }
        let mut cont = true;
        if s.emit_enabled {
            if s.first_only {
                let mut ts = s.tape.take().ok_or(EE::InvalidTarget)?;
                ts.finish_regs(s.regs);
                s.regs_active = false;
                s.first_tape = Some(
                    ts.finish(s.root_end)
                        .map_err(|_| EE::Limit(CstLimitError::NodeLimitExceeded))?,
                );
            } else if let Some(ts) = s.tape.as_mut() {
                ts.finish_regs(s.regs);
                s.regs_active = false;
                let tape = ts
                    .finish_in_place(s.root_end)
                    .map_err(|_| EE::Limit(CstLimitError::NodeLimitExceeded))?;
                if let Some(cb) = s.on_doc.as_mut() {
                    cont = cb(tape)?;
                }
            }
        }
        s.doc_idx += 1;
        Ok(cont)
    }
    #[inline(always)]
    fn on_directive(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if s.src.get(start..end).is_some_and(|b| {
            b.strip_prefix(b"%TAG")
                .is_some_and(|r| r.first().is_some_and(|c| matches!(c, b' ' | b'\t')))
        }) {
            return s.bail_fallback();
        }
        Ok(())
    }
    #[inline(always)]
    fn start_container(
        s: &mut Self::Sink,
        kind: SK,
        _: bool,
        _: u32,
        open_pos: usize,
        props: Self::Props,
    ) -> Result<(), EE> {
        if s.fallback || props.tag.is_some() || s.frames.last().is_some_and(|f| f.expect_key) {
            return s.bail_fallback();
        }
        let lo = u64::from(props.first_start.unwrap_or(open_pos as u32));
        let nk = if kind == SK::SEQUENCE {
            NK::Array
        } else {
            NK::Object
        };
        if s.emit_enabled {
            let act = s.tape.as_mut().unwrap().on_open(s.regs, lo, nk, NR::Value);
            s.check_act(act)?;
        }
        s.frames.push(DirectFrame {
            kind: nk,
            expect_key: false,
            key_mark: s.keys.len() as u32,
            slot_mark: s.hash_slots.len() as u32,
            slot_len: 0,
        });
        Ok(())
    }
    #[inline(always)]
    fn finish_container(s: &mut Self::Sink, end_pos: usize) -> Result<(), EE> {
        let frame = s.frames.pop().ok_or(EE::InvalidTarget)?;
        s.keys.truncate(frame.key_mark as usize);
        s.hash_slots.truncate(frame.slot_mark as usize);
        if s.frames.is_empty() {
            s.root_end = end_pos as u64;
        }
        if s.emit_enabled {
            let act = s
                .tape
                .as_mut()
                .unwrap()
                .on_close(s.regs, end_pos as u64, frame.kind);
            s.check_act(act)?;
        }
        Ok(())
    }
    #[inline(always)]
    fn start_entry(s: &mut Self::Sink, _: bool) -> Result<(), EE> {
        if let Some(top) = s.frames.last_mut() {
            top.expect_key = true;
        }
        Ok(())
    }
    #[inline(always)]
    fn mark_merge_key(s: &mut Self::Sink, _: (), _: (), _: bool) {
        s.fallback = true;
    }
    fn on_empty_null(
        s: &mut Self::Sink,
        props: Self::Props,
        pos: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if s.fallback || props.tag.is_some() {
            return s.bail_fallback();
        }
        if s.frames.is_empty() {
            s.root_end = pos as u64;
        }
        let role = if let Some(top) = s.frames.last_mut()
            && top.expect_key
        {
            top.expect_key = false;
            NR::Key
        } else {
            NR::Value
        };
        if matches!(s.schema, YamlSchema::Json | YamlSchema::Failsafe) {
            s.emit_plain_leaf(
                pos,
                0,
                NK::String,
                make_direct_key(DirectKeyKind::String, b""),
                role,
                tape_flags::PURE_ASCII,
            )
        } else {
            s.emit_plain_leaf(
                pos,
                0,
                NK::Null,
                make_direct_key(DirectKeyKind::Null, b""),
                role,
                0,
            )
        }
    }
    fn on_alias(
        s: &mut Self::Sink,
        _: bool,
        _: usize,
        _: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if !s.allow_aliases {
            if s.regs_active
                && let Some(ts) = s.tape.as_mut()
            {
                ts.finish_regs(s.regs);
                s.regs_active = false;
            }
            return Err(EE::SyntaxError);
        }
        s.bail_fallback()
    }
    fn on_scalar(
        s: &mut Self::Sink,
        _: bool,
        _: TK,
        flags: u8,
        parent_indent: usize,
        start: usize,
        end: usize,
        props: Self::Props,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
        if s.fallback || props.tag.is_some() {
            return s.bail_fallback();
        }
        if s.frames.is_empty() {
            s.root_end = end as u64;
        }
        let role = if let Some(top) = s.frames.last_mut()
            && top.expect_key
        {
            top.expect_key = false;
            NR::Key
        } else {
            NR::Value
        };
        let raw = &s.src[start..end];
        if (flags & (TF::SINGLE_QUOTED | TF::DOUBLE_QUOTED | TF::BLOCK_SCALAR)) == 0 {
            return if !super::has_nl_byte(raw) {
                s.emit_plain_fast(start, end, role, raw.is_ascii())
            } else {
                let val = classify_plain_for_schema(decode_plain_scalar_cow(raw), s.schema);
                s.emit_classified(start, raw, YSS::Plain, val, role, None)
            };
        }
        let style = super::style_from_flags(flags, Some(raw));
        let (decoded, _) = decode_scalar_token_cow(raw, style, parent_indent)?;
        s.emit_classified(start, raw, style, YSV::String(decoded), role, None)
    }
    #[inline(always)]
    fn on_plain_kv(
        s: &mut Self::Sink,
        ks: usize,
        ke: usize,
        vs: usize,
        ve: usize,
        ka: bool,
        va: bool,
    ) -> Result<(), EE> {
        if s.fallback {
            return s.bail_fallback();
        }
        s.emit_plain_fast(ks, ke, NR::Key, ka)?;
        s.emit_plain_fast(vs, ve, NR::Value, va)
    }
    #[inline(always)]
    fn on_plain_scalar_fast(
        s: &mut Self::Sink,
        start: usize,
        end: usize,
        ascii: bool,
    ) -> Result<(), EE> {
        if s.fallback {
            return s.bail_fallback();
        }
        s.emit_plain_fast(start, end, NR::Value, ascii)
    }
}

/// Parses the first document of a YAML 1.2 input directly into a zero-copy [`TreeTape`]
/// without cloning `src` or constructing a `CstTree`, enforcing the default maximum container
/// nesting depth (`128`) and [`DuplicateKeyPolicy::Last`].
pub fn parse_yaml_to_tape(src: &[u8]) -> Result<TreeTape<'_>, EE> {
    parse_yaml_to_tape_with_depth(src, DEFAULT_YAML_MAX_DEPTH, DuplicateKeyPolicy::Last)
}

/// Parses the first document of a YAML 1.2 input directly into a zero-copy [`TreeTape`]
/// without building a `CstTree`, validating any trailing documents in the stream.
pub fn parse_yaml_to_tape_with_depth<'a>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
) -> Result<TreeTape<'a>, EE> {
    parse_yaml_to_tape_with_schema(src, max_depth, dup_policy, YamlSchema::Core)
}

/// Parses the first document of a YAML input directly into a zero-copy [`TreeTape`] under
/// `schema` without building a `CstTree`, validating any trailing documents in the stream.
pub fn parse_yaml_to_tape_with_schema<'a>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<TreeTape<'a>, EE> {
    parse_yaml_to_tape_with_schema_offset(src, max_depth, dup_policy, schema).map_err(|e| e.err)
}

/// Parses the first document of a YAML 1.2 input directly into a zero-copy [`TreeTape`] with
/// explicit [`YamlProjectionLimits`], validating any trailing documents in the stream.
pub fn parse_yaml_to_tape_with_limits<'a>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
) -> Result<TreeTape<'a>, EE> {
    parse_yaml_to_tape_with_limits_and_schema(src, dup_policy, limits, YamlSchema::Core)
}

/// Parses the first document of a YAML input directly into a zero-copy [`TreeTape`] with explicit
/// [`YamlProjectionLimits`] and `schema`, validating any trailing documents in the stream.
pub fn parse_yaml_to_tape_with_limits_and_schema<'a>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
) -> Result<TreeTape<'a>, EE> {
    parse_yaml_to_tape_with_limits_and_seed_offset(
        src,
        dup_policy,
        limits,
        schema,
        DEFAULT_YAML_SEED,
    )
    .map_err(|e| e.err)
}

/// Parses the first document of a YAML input directly into a zero-copy [`TreeTape`] with explicit
/// [`YamlProjectionLimits`], `schema`, and hash `seed`.
pub fn parse_yaml_to_tape_with_limits_and_seed<'a>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
    seed: u64,
) -> Result<TreeTape<'a>, EE> {
    parse_yaml_to_tape_with_limits_and_seed_offset(src, dup_policy, limits, schema, seed)
        .map_err(|e| e.err)
}

pub(crate) fn parse_yaml_to_tape_with_schema_offset<'a>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<TreeTape<'a>, YamlErrorInfo> {
    let limits = YamlProjectionLimits {
        max_depth,
        ..YamlProjectionLimits::for_source_len(src.len())
    };
    parse_yaml_to_tape_with_limits_and_seed_offset(
        src,
        dup_policy,
        limits,
        schema,
        DEFAULT_YAML_SEED,
    )
}

fn parse_yaml_to_tape_with_limits_and_seed_offset<'a>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
    seed: u64,
) -> Result<TreeTape<'a>, YamlErrorInfo> {
    check_yaml_input_bytes(src).map_err(|err| YamlErrorInfo::syntax(err, 0))?;
    let sink = DirectTapeSink::new(src, dup_policy, schema, limits, true, seed, None);
    match parse_yaml_with_policy_offset::<DirectTapePolicy<'a, '_>>(sink, limits.max_depth) {
        Ok((done, _, _)) if !done.fallback => {
            return done
                .first_tape
                .ok_or_else(|| YamlErrorInfo::syntax(EE::InvalidTarget, 0));
        }
        Ok(_) => {}
        Err((EE::InvalidTarget, _, _)) => {}
        Err((err, offset, done)) => {
            return Err(if done.dup_hit {
                YamlErrorInfo::duplicate(offset)
            } else {
                YamlErrorInfo::syntax(err, offset)
            });
        }
    }
    let mut first_tape: Option<TreeTape<'a>> = None;
    parse_fast_yaml_docs_offset(src, limits, |doc, limits, budget| {
        if first_tape.is_none() {
            let ts = TapeSink::with_capacity(doc.src, doc.nodes.len());
            let (ts, _) = run_fast_projector(doc, ts, dup_policy, limits, schema, budget, seed)?;
            let tape = ts.finish(doc.root_close()).map_err(|_| {
                YamlErrorInfo::syntax(EE::Limit(CstLimitError::NodeLimitExceeded), 0)
            })?;
            first_tape = Some(tape);
        } else {
            let _ =
                run_fast_projector(doc, ValidateSink, dup_policy, limits, schema, budget, seed)?;
        }
        Ok(true)
    })?;
    first_tape.ok_or_else(|| YamlErrorInfo::syntax(EE::InvalidTarget, 0))
}

/// Streams every document in a YAML 1.2 input directly into a reused zero-copy [`TreeTape`]
/// buffer without cloning `src` or building a `CstTree`.
pub fn for_each_yaml_doc_tape<'a, E: From<EE>>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
    for_each_yaml_doc_tape_with_schema(src, max_depth, dup_policy, YamlSchema::Core, on_doc)
}

/// Streams every document in a YAML 1.2 input with explicit [`YamlProjectionLimits`] directly
/// into a reused zero-copy [`TreeTape`] buffer without cloning `src` or building a `CstTree`.
pub fn for_each_yaml_doc_tape_with_limits<'a, E: From<EE>>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
    for_each_yaml_doc_tape_with_limits_and_schema(src, dup_policy, limits, YamlSchema::Core, on_doc)
}

/// Streams every document in a YAML input under `schema` directly into a reused zero-copy
/// [`TreeTape`] buffer without cloning `src` or building a `CstTree`.
pub fn for_each_yaml_doc_tape_with_schema<'a, E: From<EE>>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
    on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
    let limits = YamlProjectionLimits {
        max_depth,
        ..YamlProjectionLimits::for_source_len(src.len())
    };
    for_each_yaml_doc_tape_with_limits_and_schema(src, dup_policy, limits, schema, on_doc)
}

/// Streams every document in a YAML input with explicit [`YamlProjectionLimits`] and `schema`
/// directly into a reused zero-copy [`TreeTape`] buffer without cloning `src` or building a
/// `CstTree`.
pub fn for_each_yaml_doc_tape_with_limits_and_schema<'a, E: From<EE>>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
    mut on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
    enum Wrap<E> {
        User(E),
        Yaml(YamlErrorInfo),
    }
    impl<E> From<YamlErrorInfo> for Wrap<E> {
        fn from(y: YamlErrorInfo) -> Self {
            Self::Yaml(y)
        }
    }
    match for_each_yaml_doc_tape_with_limits_and_schema_offset::<Wrap<E>>(
        src,
        dup_policy,
        limits,
        schema,
        |t| on_doc(t).map_err(Wrap::User),
    ) {
        Ok(()) => Ok(()),
        Err(Wrap::User(e)) => Err(e),
        Err(Wrap::Yaml(y)) => Err(E::from(y.err)),
    }
}

pub(crate) fn for_each_yaml_doc_tape_with_schema_offset<'a, E: From<YamlErrorInfo>>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
    on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
    let limits = YamlProjectionLimits {
        max_depth,
        ..YamlProjectionLimits::for_source_len(src.len())
    };
    for_each_yaml_doc_tape_with_limits_and_schema_offset(src, dup_policy, limits, schema, on_doc)
}

fn for_each_yaml_doc_tape_with_limits_and_schema_offset<'a, E: From<YamlErrorInfo>>(
    src: &'a [u8],
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
    mut on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
    let seed = DEFAULT_YAML_SEED;
    check_yaml_input_bytes(src).map_err(|err| E::from(YamlErrorInfo::syntax(err, 0)))?;
    let mut user_err: Option<E> = None;
    let mut direct_err: Option<YamlErrorInfo> = None;
    let mut emitted_docs = 0usize;
    let mut need_fallback = false;
    {
        let mut cb = |tape: &TreeTape<'a>| -> Result<bool, EE> {
            match on_doc(tape) {
                Ok(()) => {
                    emitted_docs += 1;
                    Ok(true)
                }
                Err(e) => {
                    user_err = Some(e);
                    Ok(false)
                }
            }
        };
        let sink = DirectTapeSink::new(src, dup_policy, schema, limits, false, seed, Some(&mut cb));
        match parse_yaml_with_policy_offset::<DirectTapePolicy<'a, '_>>(sink, limits.max_depth) {
            Ok((done, _, _)) => {
                if done.fallback {
                    need_fallback = true;
                }
            }
            Err((EE::InvalidTarget, _, _)) => {
                need_fallback = true;
            }
            Err((err, offset, done)) => {
                direct_err = Some(if done.dup_hit {
                    YamlErrorInfo::duplicate(offset)
                } else {
                    YamlErrorInfo::syntax(err, offset)
                });
            }
        }
    }
    if let Some(e) = user_err {
        return Err(e);
    }
    if let Some(info) = direct_err {
        return Err(E::from(info));
    }
    if !need_fallback {
        return Ok(());
    }
    let mut reusable_sink = Some(TapeSink::with_capacity(src, (src.len() >> 4).min(256)));
    let mut doc_idx = 0usize;
    let parse_res = parse_fast_yaml_docs_offset(src, limits, |doc, limits, budget| {
        let cur = doc_idx;
        doc_idx += 1;
        if cur < emitted_docs {
            let _ =
                run_fast_projector(doc, ValidateSink, dup_policy, limits, schema, budget, seed)?;
            return Ok(true);
        }
        let mut ts = reusable_sink.take().unwrap();
        ts.reset();
        let (mut ts, _) = run_fast_projector(doc, ts, dup_policy, limits, schema, budget, seed)?;
        let res = {
            let tape = ts.finish_in_place(doc.root_close()).map_err(|_| {
                YamlErrorInfo::syntax(EE::Limit(CstLimitError::NodeLimitExceeded), 0)
            })?;
            on_doc(tape)
        };
        reusable_sink = Some(ts);
        match res {
            Ok(()) => Ok(true),
            Err(e) => {
                user_err = Some(e);
                Ok(false)
            }
        }
    });
    if let Some(e) = user_err {
        return Err(e);
    }
    parse_res?;
    Ok(())
}

#[cfg(test)]
mod zero_cst_tests {
    use super::*;
    #[cfg(feature = "cst")]
    use crate::formats::yaml::cst::parse_yaml_cst;
    use crate::formats::yaml::cst::{validate_yaml, validate_yaml_with_depth};
    #[cfg(feature = "cst")]
    use crate::model::cst::source::SourceBuf;
    use alloc::string::String;

    fn assert_yaml_zero_cst_matches_cst(src: &[u8], policy: DuplicateKeyPolicy) {
        let mut fast_docs = Vec::new();
        let fast_res = for_each_yaml_doc_tape::<EE>(src, DEFAULT_YAML_MAX_DEPTH, policy, |tape| {
            let nodes = tape.nodes().to_vec();
            let raw: Vec<Option<Vec<u8>>> = nodes
                .iter()
                .map(|&n| tape.raw_bytes(n).map(<[u8]>::to_vec))
                .collect();
            let lens: Vec<(u32, u32)> = (0..nodes.len() as u32)
                .filter_map(|idx| tape.container_len(idx).map(|c| (idx, c)))
                .collect();
            fast_docs.push((nodes, raw, lens, tape.root_close()));
            Ok(())
        });

        if policy == DuplicateKeyPolicy::Last {
            let val_res = validate_yaml(src);
            assert_eq!(
                val_res.is_ok(),
                fast_res.is_ok(),
                "validate_yaml mismatch for {:?}: fast={:?}, val={:?}",
                core::str::from_utf8(src),
                fast_res.as_ref().err(),
                val_res.err()
            );
            let single_res = parse_yaml_to_tape(src);
            assert_eq!(
                single_res.is_ok(),
                fast_res.is_ok(),
                "parse_yaml_to_tape mismatch for {:?}",
                core::str::from_utf8(src)
            );
        }

        #[cfg(feature = "cst")]
        {
            let cst_res = SourceBuf::from_utf8(src.to_vec())
                .map_err(EE::Limit)
                .and_then(|sb| {
                    let tree = parse_yaml_cst(sb)?;
                    let mut docs = Vec::new();
                    for i in 0..document_nodes(&tree).len() {
                        let (tape, _, _) = project_yaml_document_tape(&tree, i, policy)?;
                        let nodes = tape.nodes().to_vec();
                        let raw: Vec<Option<Vec<u8>>> = nodes
                            .iter()
                            .map(|&n| tape.raw_bytes(n).map(<[u8]>::to_vec))
                            .collect();
                        let lens: Vec<(u32, u32)> = (0..nodes.len() as u32)
                            .filter_map(|idx| tape.container_len(idx).map(|c| (idx, c)))
                            .collect();
                        docs.push((nodes, raw, lens, tape.root_close()));
                    }
                    Ok(docs)
                });

            match (cst_res, fast_res) {
                (Err(_), Err(_)) => {}
                (Ok(cd), Ok(())) => {
                    assert_eq!(
                        fast_docs.len(),
                        cd.len(),
                        "doc count mismatch for {:?}",
                        core::str::from_utf8(src)
                    );
                    for (di, ((cn, cr, cl, crc), (fnodes, fraw, flens, frc))) in
                        cd.iter().zip(fast_docs.iter()).enumerate()
                    {
                        assert_eq!(
                            fnodes.len(),
                            cn.len(),
                            "doc {di} node count mismatch for {:?}",
                            core::str::from_utf8(src)
                        );
                        for (ni, (&c, &f)) in cn.iter().zip(fnodes.iter()).enumerate() {
                            assert_eq!(
                                (f.kind(), f.role(), f.flags(), f.n()),
                                (c.kind(), c.role(), c.flags(), c.n()),
                                "doc {di} node {ni} meta mismatch for {:?}",
                                core::str::from_utf8(src)
                            );
                            if (f.flags() & tape_flags::IN_ARENA) == 0
                                && (c.flags() & tape_flags::IN_ARENA) == 0
                            {
                                assert_eq!(f.lo, c.lo, "doc {di} node {ni} lo mismatch");
                            }
                            assert_eq!(fraw[ni], cr[ni], "doc {di} node {ni} raw mismatch");
                        }
                        assert_eq!(flens, cl, "doc {di} container lens mismatch");
                        assert_eq!(frc, crc, "doc {di} root_close mismatch");
                    }
                }
                (c, f) => panic!(
                    "verdict mismatch ({policy:?}) for {:?}: cst={:?}, fast={:?}",
                    core::str::from_utf8(src),
                    c.err(),
                    f.err()
                ),
            }
        }
    }

    #[test]
    fn zero_cst_yaml_matches_cst_across_yaml12_corpus() {
        let cases: &[&[u8]] = &[
            b"",
            b"# only comment\n",
            b"\xEF\xBB\xBFa: 1\nb: true\nc: null\nd: 0x10\ne: 0o77\nf: .inf\ng: -.inf\nh: .nan\n",
            b"%YAML 1.2\n%TAG !e! tag:example.com,2000:app/\n---\n!e!foo bar\n...\n---\n[1, {a: 'it''s', b: \"a\\nb\"}, [k: v]]\n",
            b"base: &b\n  x: 1\n  y: 2\nchild:\n  <<: *b\n  y: 9\n  z: *b\n",
            b"a: &a\n  k: 1\nb: &b\n  k: 2\n  m: 3\nc:\n  <<: [*a, *b]\n  n: 4\n",
            b"? &k [1, 2]\n: first\n*k : second\n",
            b"a: &x old\nold: 0\n? [&x new]\n: 1\n*x : 2\n",
            b"lit: |-\n  line1\n  line2\nfold: >2+\n    p1\n    p2\n\n",
            b"a: 1\na: 2\n",
            b"1: int\n'1': str\n0x1: hex\n",
            b"!!str 123\n",
            b"!!int '42'\n",
            b"!!bool true\n",
            b"!!null ~\n",
            b"!!float 3\n",
            b"a:\n",
            b"---\n---\n",
            // Invalid cases
            b"a: *missing\n",
            b"a: &c [*c]\n",
            b"a:\n  <<: 123\n",
            b"a:\n  <<: [123]\n",
            b"!!int 'not_a_number'\n",
            b"!!bool 'maybe'\n",
            b"!undef!tag val\n",
            b"a: \"unterminated\n",
            b"a:\n\t- bad_tab\n",
            b"a: \x01ctrl\n",
            b"a: \xFF\xFE\n",
            b"[1, 2",
        ];
        for &src in cases {
            for policy in [
                DuplicateKeyPolicy::Last,
                DuplicateKeyPolicy::First,
                DuplicateKeyPolicy::All,
                DuplicateKeyPolicy::Refuse,
            ] {
                assert_yaml_zero_cst_matches_cst(src, policy);
            }
        }
        let deep = b"a:\n  b:\n    c: 1\n";
        assert!(validate_yaml_with_depth(deep, 3).is_ok());
        assert_eq!(
            validate_yaml_with_depth(deep, 2).unwrap_err(),
            EE::Limit(CstLimitError::DepthExceeded)
        );
        assert!(parse_yaml_to_tape_with_depth(deep, 3, DuplicateKeyPolicy::Last).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_depth(deep, 2, DuplicateKeyPolicy::Last).unwrap_err(),
            EE::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(
            for_each_yaml_doc_tape::<EE>(deep, 2, DuplicateKeyPolicy::Last, |_| Ok(()))
                .unwrap_err(),
            EE::Limit(CstLimitError::DepthExceeded)
        );
        // Alias expansion that exceeds max_depth in FastBackend also reports DepthExceeded.
        let alias_deep = b"x: &x\n  b: 1\nc:\n  d: *x\n";
        assert!(parse_yaml_to_tape_with_depth(alias_deep, 3, DuplicateKeyPolicy::Last).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_depth(alias_deep, 2, DuplicateKeyPolicy::Last).unwrap_err(),
            EE::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(
            for_each_yaml_doc_tape::<EE>(alias_deep, 2, DuplicateKeyPolicy::Last, |_| Ok(()))
                .unwrap_err(),
            EE::Limit(CstLimitError::DepthExceeded)
        );
    }

    #[test]
    fn yaml_security_scoping_and_complex_key_regressions() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        // 1. Pre-charge scalar cap before decode on alias expansion.
        let big = alloc::format!("a: &s \"{}\"\nb: *s\n", "x".repeat(2048));
        let tight_bytes = YamlProjectionLimits {
            max_alias_bytes: 512,
            ..YamlProjectionLimits::for_source_len(big.len())
        };
        assert!(
            parse_yaml_to_tape_with_limits(big.as_bytes(), DuplicateKeyPolicy::Last, tight_bytes)
                .is_err()
        );

        // 2. Multi-doc stream shares StreamBudget across all `---` documents.
        let mut multi = Vec::new();
        for _ in 0..40 {
            multi.extend_from_slice(b"---\na: &x [1, 2, 3, 4]\nb: *x\n");
        }
        let tight_nodes = YamlProjectionLimits {
            max_alias_nodes: 50,
            ..YamlProjectionLimits::for_source_len(multi.len())
        };
        assert!(
            parse_yaml_to_tape_with_limits(&multi, DuplicateKeyPolicy::Last, tight_nodes).is_err()
        );

        // 3. allow_aliases: false rejects direct aliases, key aliases, merge aliases, and validate.
        let no_alias = YamlProjectionLimits {
            allow_aliases: false,
            ..YamlProjectionLimits::default()
        };
        for src in [
            b"a: &x 1\nb: *x\n".as_slice(),
            b"a: &k key\n*k: 1\n".as_slice(),
            b"a: &m {x: 1}\nb:\n  <<: *m\n".as_slice(),
        ] {
            assert!(
                parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, no_alias).is_err(),
                "must reject alias in {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                validate_yaml_with_limits(src, no_alias).is_err(),
                "validate must reject alias in {:?}",
                core::str::from_utf8(src)
            );
        }

        // 4. Lexical anchor scoping across redefinition.
        let redef = b"first: &x 1\nb: &b\n  a: *x\nredef: &x 2\ncopy: *b\n";
        let tape = parse_yaml_to_tape(redef).expect("redef valid");
        let last = tape
            .nodes()
            .iter()
            .rev()
            .find(|n| n.kind() == Some(NK::Number))
            .unwrap();
        assert_eq!(tape.raw_bytes(*last), Some(b"1".as_slice()));
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(redef.to_vec()).unwrap()).unwrap();
            let (ctape, _, _) =
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap();
            let clast = ctape
                .nodes()
                .iter()
                .rev()
                .find(|n| n.kind() == Some(NK::Number))
                .unwrap();
            assert_eq!(ctape.raw_bytes(*clast), Some(b"1".as_slice()));
        }

        // 5. Anchors defined inside a merge sequence visible to subsequent elements.
        let merge_seq = b"target:\n  <<: [&m {x: 1}, *m]\n";
        assert_yaml_zero_cst_matches_cst(merge_seq, DuplicateKeyPolicy::Last);
        assert!(parse_yaml_to_tape(merge_seq).is_ok());

        // 6. canonical_complex_key matches across backends with comment + anchor on complex key.
        let ckey_dup = b"? &a # note\n  [1, 2]\n: 10\n? [1, 2]\n: 20\n";
        assert!(parse_yaml_to_tape_with_depth(ckey_dup, 128, DuplicateKeyPolicy::Refuse).is_err());
        assert_yaml_zero_cst_matches_cst(ckey_dup, DuplicateKeyPolicy::Refuse);
        assert_yaml_zero_cst_matches_cst(ckey_dup, DuplicateKeyPolicy::Last);

        // 7. Mid-stream UTF-8 BOM after `...` (including blank/comment/consecutive BOM lines and BOM before `---`).
        for bom_stream in [
            b"a: 1\n...\n\xEF\xBB\xBFb: 2\n".as_slice(),
            b"a: 1\n...\n\n# between\n\xEF\xBB\xBFb: 2\n".as_slice(),
            b"a: 1\n...\n\xEF\xBB\xBF\n\xEF\xBB\xBFb: 2\n".as_slice(),
            b"a: 1\n\xEF\xBB\xBF---\nb: 2\n".as_slice(),
            b"hello\n\xEF\xBB\xBF---\nworld\n".as_slice(),
            b"|\nhello\n\xEF\xBB\xBF---\nworld\n".as_slice(),
        ] {
            assert_yaml_zero_cst_matches_cst(bom_stream, DuplicateKeyPolicy::Last);
            let mut count = 0usize;
            for_each_yaml_doc_tape::<EE>(bom_stream, 128, DuplicateKeyPolicy::Last, |_| {
                count += 1;
                Ok(())
            })
            .unwrap();
            assert_eq!(count, 2);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(bom_stream.to_vec()).unwrap())
                    .expect("BOM stream CST parse");
                assert_eq!(tree.render(), bom_stream);
            }
        }

        // 8. Mismatched flow bracket rejected.
        assert!(validate_yaml(b"[1, 2}\n").is_err());

        // 9. allow_aliases: false rejects dropped dup keys, complex keys, and shadowed merge maps.
        for alias_bypass in [
            b"x: &x 1\nk: *x\nk: 2\n".as_slice(),
            b"x: &x 1\n? [*x]\n: 2\n".as_slice(),
            b"x: &x 1\nt:\n  k: 2\n  <<: {k: *x}\n".as_slice(),
        ] {
            assert!(
                parse_yaml_to_tape_with_limits(alias_bypass, DuplicateKeyPolicy::Last, no_alias)
                    .is_err(),
                "parse_yaml_to_tape_with_limits bypassed allow_aliases for {:?}",
                core::str::from_utf8(alias_bypass)
            );
            assert!(
                for_each_yaml_doc_tape_with_limits::<EE>(
                    alias_bypass,
                    DuplicateKeyPolicy::Last,
                    no_alias,
                    |_| Ok(()),
                )
                .is_err(),
                "for_each_yaml_doc_tape_with_limits bypassed allow_aliases for {:?}",
                core::str::from_utf8(alias_bypass)
            );
            let ref_err = validate_yaml_refuse_dups_with_limits_offset(
                alias_bypass,
                no_alias,
                YamlSchema::Core,
            )
            .expect_err("validate_yaml_refuse_dups_with_limits_offset must reject alias");
            assert!(
                !ref_err.duplicate_key,
                "expected alias error rather than dup key for {:?}",
                core::str::from_utf8(alias_bypass)
            );
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(alias_bypass.to_vec()).unwrap())
                    .expect("valid YAML CST with anchor");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        no_alias,
                    )
                    .is_err(),
                    "project_yaml_document_tape_with_limits bypassed allow_aliases for {:?}",
                    core::str::from_utf8(alias_bypass)
                );
            }
        }

        // 10. Multi-doc %TAG expansion budget is shared across `---` documents.
        let mut tag_stream = Vec::new();
        for _ in 0..8 {
            tag_stream
                .extend_from_slice(b"%TAG !e! tag:example.com,2000:app/\n---\n!e!foo bar\n...\n");
        }
        let tight_tags = YamlProjectionLimits {
            max_expanded_tag_bytes: 64,
            ..YamlProjectionLimits::for_source_len(tag_stream.len())
        };
        assert!(
            validate_yaml_with_limits(&tag_stream, tight_tags).is_err(),
            "validate_yaml_with_limits must enforce shared max_expanded_tag_bytes"
        );
        assert!(
            parse_yaml_to_tape_with_limits(&tag_stream, DuplicateKeyPolicy::Last, tight_tags)
                .is_err(),
            "parse_yaml_to_tape_with_limits must enforce shared max_expanded_tag_bytes"
        );
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                &tag_stream,
                DuplicateKeyPolicy::Last,
                tight_tags,
                |_| Ok(()),
            )
            .is_err(),
            "for_each_yaml_doc_tape_with_limits must enforce shared max_expanded_tag_bytes"
        );

        // 11. Custom max_tag_handles and max_tag_prefix_bytes are enforced across all entry points.
        let tag_dir_src = b"%TAG !e! tag:example.com,2000:app/\n---\nfoo: bar\n";
        let no_tag_handles = YamlProjectionLimits {
            max_tag_handles: 0,
            ..YamlProjectionLimits::for_source_len(tag_dir_src.len())
        };
        let short_tag_prefix = YamlProjectionLimits {
            max_tag_prefix_bytes: 8,
            ..YamlProjectionLimits::for_source_len(tag_dir_src.len())
        };
        for lim in [no_tag_handles, short_tag_prefix] {
            assert!(validate_yaml_with_limits(tag_dir_src, lim).is_err());
            assert!(
                validate_yaml_refuse_dups_with_limits_offset(tag_dir_src, lim, YamlSchema::Core)
                    .is_err()
            );
            assert!(
                parse_yaml_to_tape_with_limits(tag_dir_src, DuplicateKeyPolicy::Last, lim).is_err()
            );
            assert!(
                for_each_yaml_doc_tape_with_limits::<EE>(
                    tag_dir_src,
                    DuplicateKeyPolicy::Last,
                    lim,
                    |_| Ok(()),
                )
                .is_err()
            );
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(tag_dir_src.to_vec()).unwrap())
                    .expect("CST parse for %TAG directive");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        lim,
                    )
                    .is_err()
                );
            }
        }
        // Raising max_tag_handles above default 64 and max_tag_prefix_bytes above default 4096
        // must work identically across all non-CST limit-accepting entry points.
        let mut many_handles = String::new();
        for i in 0..65 {
            use core::fmt::Write;
            writeln!(many_handles, "%TAG !t{i}! tag:example.com,2000:app{i}/").unwrap();
        }
        many_handles.push_str("---\nfoo: bar\n");
        let many_handles_bytes = many_handles.as_bytes();
        let default_many = YamlProjectionLimits::for_source_len(many_handles_bytes.len());
        let raised_handles = YamlProjectionLimits {
            max_tag_handles: 65,
            ..default_many
        };
        assert!(validate_yaml_with_limits(many_handles_bytes, default_many).is_err());
        assert!(validate_yaml_with_limits(many_handles_bytes, raised_handles).is_ok());
        assert!(
            validate_yaml_refuse_dups_with_limits_offset(
                many_handles_bytes,
                raised_handles,
                YamlSchema::Core,
            )
            .is_ok()
        );
        assert!(
            parse_yaml_to_tape_with_limits(
                many_handles_bytes,
                DuplicateKeyPolicy::Last,
                raised_handles,
            )
            .is_ok()
        );
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                many_handles_bytes,
                DuplicateKeyPolicy::Last,
                raised_handles,
                |_| Ok(()),
            )
            .is_ok()
        );

        let long_prefix = alloc::format!(
            "%TAG !e! tag:example.com,2000:{}/\n---\nfoo: bar\n",
            "a".repeat(4075)
        );
        let long_prefix_bytes = long_prefix.as_bytes();
        let default_long = YamlProjectionLimits::for_source_len(long_prefix_bytes.len());
        let raised_prefix = YamlProjectionLimits {
            max_tag_prefix_bytes: 4097,
            ..default_long
        };
        assert!(validate_yaml_with_limits(long_prefix_bytes, default_long).is_err());
        assert!(validate_yaml_with_limits(long_prefix_bytes, raised_prefix).is_ok());
        assert!(
            validate_yaml_refuse_dups_with_limits_offset(
                long_prefix_bytes,
                raised_prefix,
                YamlSchema::Core,
            )
            .is_ok()
        );
        assert!(
            parse_yaml_to_tape_with_limits(
                long_prefix_bytes,
                DuplicateKeyPolicy::Last,
                raised_prefix,
            )
            .is_ok()
        );
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                long_prefix_bytes,
                DuplicateKeyPolicy::Last,
                raised_prefix,
                |_| Ok(()),
            )
            .is_ok()
        );

        // Explicit seed entry point agrees with default seed on >16-key mappings (crossing
        // `SMALL_MAP_DEDUP_THRESHOLD`) across both `DirectTapeSink` and `FastBackend::hash_seed`.
        let mut seeded_plain = String::new();
        for i in 0..24 {
            use core::fmt::Write;
            writeln!(seeded_plain, "k{i:02}: {i}").unwrap();
        }
        let seeded_src = seeded_plain.as_bytes();
        let seeded_lim = YamlProjectionLimits::for_source_len(seeded_src.len());
        let seeded_tape_a = parse_yaml_to_tape_with_limits_and_seed(
            seeded_src,
            DuplicateKeyPolicy::Refuse,
            seeded_lim,
            YamlSchema::Core,
            0xDEAD_BEEF_CAFE_BABE,
        )
        .expect("seeded YAML plain parse A should succeed");
        let seeded_tape_b = parse_yaml_to_tape_with_limits_and_seed(
            seeded_src,
            DuplicateKeyPolicy::Refuse,
            seeded_lim,
            YamlSchema::Core,
            0x0FED_CBA9_8765_4321,
        )
        .expect("seeded YAML plain parse B should succeed");
        let default_tape =
            parse_yaml_to_tape_with_limits(seeded_src, DuplicateKeyPolicy::Refuse, seeded_lim)
                .expect("default-seeded YAML plain parse should succeed");
        assert_eq!(seeded_tape_a.container_len(0), Some(24));
        assert_eq!(seeded_tape_a.nodes().len(), default_tape.nodes().len());
        assert_eq!(seeded_tape_b.nodes().len(), default_tape.nodes().len());

        let mut seeded_plain_dup = seeded_plain;
        seeded_plain_dup.push_str("k05: 999\n");
        let dup_bytes = seeded_plain_dup.as_bytes();
        assert!(
            parse_yaml_to_tape_with_limits_and_seed(
                dup_bytes,
                DuplicateKeyPolicy::Refuse,
                YamlProjectionLimits::for_source_len(dup_bytes.len()),
                YamlSchema::Core,
                42,
            )
            .is_err()
        );

        let mut seeded_alias = String::from("base: &b 1\nk01: *b\nk02: !!str 2\n");
        for i in 3..24 {
            use core::fmt::Write;
            writeln!(seeded_alias, "k{i:02}: {i}").unwrap();
        }
        let alias_src = seeded_alias.as_bytes();
        let alias_lim = YamlProjectionLimits::for_source_len(alias_src.len());
        let alias_tape_a = parse_yaml_to_tape_with_limits_and_seed(
            alias_src,
            DuplicateKeyPolicy::Refuse,
            alias_lim,
            YamlSchema::Core,
            0xDEAD_BEEF_CAFE_BABE,
        )
        .expect("seeded YAML alias/tag parse A should succeed");
        let alias_tape_b = parse_yaml_to_tape_with_limits_and_seed(
            alias_src,
            DuplicateKeyPolicy::Refuse,
            alias_lim,
            YamlSchema::Core,
            0x0FED_CBA9_8765_4321,
        )
        .expect("seeded YAML alias/tag parse B should succeed");
        let alias_default =
            parse_yaml_to_tape_with_limits(alias_src, DuplicateKeyPolicy::Refuse, alias_lim)
                .expect("default-seeded YAML alias/tag parse should succeed");
        assert_eq!(alias_tape_a.container_len(0), Some(24));
        assert_eq!(alias_tape_a.nodes().len(), alias_default.nodes().len());
        assert_eq!(alias_tape_b.nodes().len(), alias_default.nodes().len());

        let mut alias_dup = seeded_alias;
        alias_dup.push_str("k05: *b\n");
        let alias_dup_bytes = alias_dup.as_bytes();
        let alias_dup_lim = YamlProjectionLimits::for_source_len(alias_dup_bytes.len());
        assert!(
            parse_yaml_to_tape_with_limits_and_seed(
                alias_dup_bytes,
                DuplicateKeyPolicy::Refuse,
                alias_dup_lim,
                YamlSchema::Core,
                42,
            )
            .is_err()
        );
        let alias_dup_last_a = parse_yaml_to_tape_with_limits_and_seed(
            alias_dup_bytes,
            DuplicateKeyPolicy::Last,
            alias_dup_lim,
            YamlSchema::Core,
            0xDEAD_BEEF_CAFE_BABE,
        )
        .expect("seeded YAML alias/tag Last-policy dedup A should succeed");
        let alias_dup_last_b = parse_yaml_to_tape_with_limits_and_seed(
            alias_dup_bytes,
            DuplicateKeyPolicy::Last,
            alias_dup_lim,
            YamlSchema::Core,
            0x0FED_CBA9_8765_4321,
        )
        .expect("seeded YAML alias/tag Last-policy dedup B should succeed");
        assert_eq!(alias_dup_last_a.container_len(0), Some(24));
        assert_eq!(
            alias_dup_last_a.nodes().len(),
            alias_dup_last_b.nodes().len()
        );

        // Raising max_tag_handles / max_tag_prefix_bytes on a second document after Doc 0 has
        // already been emitted through DirectTapeSink.
        let mut doc2_handles = String::from("first: 1\n...\n");
        for i in 0..65 {
            use core::fmt::Write;
            writeln!(doc2_handles, "%TAG !t{i}! tag:example.com,2000:app{i}/").unwrap();
        }
        doc2_handles.push_str("---\nfoo: bar\n");
        let doc2_handles_bytes = doc2_handles.as_bytes();
        let doc2_default_handles = YamlProjectionLimits::for_source_len(doc2_handles_bytes.len());
        let doc2_raised_handles = YamlProjectionLimits {
            max_tag_handles: 65,
            ..doc2_default_handles
        };
        let mut emitted = 0usize;
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                doc2_handles_bytes,
                DuplicateKeyPolicy::Last,
                doc2_default_handles,
                |_| {
                    emitted += 1;
                    Ok(())
                },
            )
            .is_err()
        );
        assert_eq!(emitted, 1, "Doc 0 should be emitted before Doc 1 fails");
        emitted = 0;
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                doc2_handles_bytes,
                DuplicateKeyPolicy::Last,
                doc2_raised_handles,
                |_| {
                    emitted += 1;
                    Ok(())
                },
            )
            .is_ok()
        );
        assert_eq!(emitted, 2);

        let doc2_prefix = alloc::format!(
            "first: 1\n...\n%TAG !e! tag:example.com,2000:{}/\n---\nfoo: bar\n",
            "a".repeat(4075)
        );
        let doc2_prefix_bytes = doc2_prefix.as_bytes();
        let doc2_default_prefix = YamlProjectionLimits::for_source_len(doc2_prefix_bytes.len());
        let doc2_raised_prefix = YamlProjectionLimits {
            max_tag_prefix_bytes: 4097,
            ..doc2_default_prefix
        };
        emitted = 0;
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                doc2_prefix_bytes,
                DuplicateKeyPolicy::Last,
                doc2_default_prefix,
                |_| {
                    emitted += 1;
                    Ok(())
                },
            )
            .is_err()
        );
        assert_eq!(emitted, 1, "Doc 0 should be emitted before Doc 1 fails");
        emitted = 0;
        assert!(
            for_each_yaml_doc_tape_with_limits::<EE>(
                doc2_prefix_bytes,
                DuplicateKeyPolicy::Last,
                doc2_raised_prefix,
                |_| {
                    emitted += 1;
                    Ok(())
                },
            )
            .is_ok()
        );
        assert_eq!(emitted, 2);

        // 12. Inner tags on complex mapping keys must not be stripped during canonicalization.
        let tagged_ckey = b"? !!str 1: a\n: 10\n? 1: a\n: 20\n";
        assert_yaml_zero_cst_matches_cst(tagged_ckey, DuplicateKeyPolicy::Refuse);
        assert_yaml_zero_cst_matches_cst(tagged_ckey, DuplicateKeyPolicy::Last);
        let tape = parse_yaml_to_tape_with_depth(tagged_ckey, 128, DuplicateKeyPolicy::Refuse)
            .expect("tagged and untagged complex keys must stay distinct");
        assert_eq!(tape.container_len(0), Some(2));
        let outer_and_inner_ckey = b"? &outer\n  !!str 1: a\n: 10\n? !!str 1: a\n: 20\n";
        assert!(
            parse_yaml_to_tape_with_depth(outer_and_inner_ckey, 128, DuplicateKeyPolicy::Refuse)
                .is_err()
        );
        assert_yaml_zero_cst_matches_cst(outer_and_inner_ckey, DuplicateKeyPolicy::Refuse);
        assert_yaml_zero_cst_matches_cst(outer_and_inner_ckey, DuplicateKeyPolicy::Last);
    }

    #[test]
    fn skip_balanced_flow_mismatch_memoization_and_valid_multiline() {
        let deep_same_line = alloc::format!("{}{}", "[".repeat(128), "}");
        let deep_multiline = alloc::format!("{}\n{}", "[".repeat(128), "}");
        let nested_mismatch_seq = b"[ [1, 2}, [3, 4] ]";
        let nested_mismatch_map = b"{ a: [1, 2} ]";
        for bad in [
            deep_same_line.as_bytes(),
            deep_multiline.as_bytes(),
            nested_mismatch_seq.as_slice(),
            nested_mismatch_map.as_slice(),
        ] {
            assert!(validate_yaml(bad).is_err());
            assert!(parse_yaml_to_tape(bad).is_err());
            assert_yaml_zero_cst_matches_cst(bad, DuplicateKeyPolicy::Last);
        }

        let valid_multiline = b"[ {a: 1}, [2, 3]: 4\n]";
        assert!(validate_yaml(valid_multiline).is_ok());
        let tape = parse_yaml_to_tape(valid_multiline)
            .expect("valid multiline flow container with closed inner sibling");
        assert_eq!(tape.nodes()[0].kind(), Some(NK::Array));
        assert_eq!(tape.container_len(0), Some(2));
        assert_yaml_zero_cst_matches_cst(valid_multiline, DuplicateKeyPolicy::Last);
    }

    #[test]
    fn unified_doc0_bom_boundary_cases() {
        let after_nl = b"\n\xEF\xBB\xBFfoo\n";
        let tape_nl = parse_yaml_to_tape(after_nl).expect("BOM after leading newline");
        assert_eq!(
            tape_nl.raw_bytes(tape_nl.nodes()[0]),
            Some("\u{FEFF}foo".as_bytes()),
            "BOM after leading newline must not be stripped as stream BOM"
        );
        assert_yaml_zero_cst_matches_cst(after_nl, DuplicateKeyPolicy::Last);

        let double_bom = b"\xEF\xBB\xBF\xEF\xBB\xBFfoo\n";
        let tape_double = parse_yaml_to_tape(double_bom).expect("double leading BOM");
        assert_eq!(
            tape_double.raw_bytes(tape_double.nodes()[0]),
            Some("\u{FEFF}foo".as_bytes()),
            "second consecutive BOM must stay literal"
        );
        assert_yaml_zero_cst_matches_cst(double_bom, DuplicateKeyPolicy::Last);

        let bom_only = b"\xEF\xBB\xBF";
        let tape_only = parse_yaml_to_tape(bom_only).expect("BOM-only YAML stream");
        assert_eq!(tape_only.nodes()[0].kind(), Some(NK::Null));
        assert_yaml_zero_cst_matches_cst(bom_only, DuplicateKeyPolicy::Last);

        let trailing_bom = b"a: 1\n...\n\xEF\xBB\xBF";
        let mut docs = 0usize;
        for_each_yaml_doc_tape::<EE>(
            trailing_bom,
            DEFAULT_YAML_MAX_DEPTH,
            DuplicateKeyPolicy::Last,
            |_| {
                docs += 1;
                Ok(())
            },
        )
        .expect("trailing BOM after ...");
        assert_eq!(docs, 1);
        assert_yaml_zero_cst_matches_cst(trailing_bom, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(trailing_bom.to_vec()).unwrap())
                .expect("CST parse for trailing BOM after ...");
            assert_eq!(tree.render().as_slice(), trailing_bom);
        }

        let after_end_double_bom = b"a: 1\n...\n\xEF\xBB\xBF\xEF\xBB\xBFfoo\n";
        let mut second_doc_bytes: Vec<Option<Vec<u8>>> = Vec::new();
        for_each_yaml_doc_tape::<EE>(
            after_end_double_bom,
            DEFAULT_YAML_MAX_DEPTH,
            DuplicateKeyPolicy::Last,
            |tape| {
                second_doc_bytes.push(tape.raw_bytes(tape.nodes()[0]).map(<[u8]>::to_vec));
                Ok(())
            },
        )
        .expect("consecutive same-line BOMs after ...");
        assert_eq!(second_doc_bytes.len(), 2);
        assert_eq!(
            second_doc_bytes[1].as_deref(),
            Some("\u{FEFF}foo".as_bytes()),
            "second consecutive same-line BOM after ... must stay literal"
        );
        assert_yaml_zero_cst_matches_cst(after_end_double_bom, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(after_end_double_bom.to_vec()).unwrap())
                .expect("CST parse for consecutive same-line BOMs after ...");
            assert_eq!(tree.render().as_slice(), after_end_double_bom);
        }

        let after_end_nl_boms = b"a: 1\n...\n\xEF\xBB\xBF\n\xEF\xBB\xBFb: 2\n";
        let mut nl_doc_keys: Vec<Option<Vec<u8>>> = Vec::new();
        for_each_yaml_doc_tape::<EE>(
            after_end_nl_boms,
            DEFAULT_YAML_MAX_DEPTH,
            DuplicateKeyPolicy::Last,
            |tape| {
                assert_eq!(tape.nodes()[0].kind(), Some(NK::Object));
                nl_doc_keys.push(tape.raw_bytes(tape.nodes()[1]).map(<[u8]>::to_vec));
                Ok(())
            },
        )
        .expect("newline-separated BOMs after ...");
        assert_eq!(nl_doc_keys.len(), 2);
        assert_eq!(
            nl_doc_keys[1].as_deref(),
            Some(b"b".as_slice()),
            "newline-separated BOMs after ... must both be stripped"
        );
        assert_yaml_zero_cst_matches_cst(after_end_nl_boms, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(after_end_nl_boms.to_vec()).unwrap())
                .expect("CST parse for newline-separated BOMs after ...");
            assert_eq!(tree.render().as_slice(), after_end_nl_boms);
        }

        // Consecutive BOM before `---` must keep the second BOM literal instead of
        // misclassifying it as a `BOM + ---` document start marker.
        let double_bom_dashes = b"\xEF\xBB\xBF\xEF\xBB\xBF---\n";
        let mut dash_docs = Vec::new();
        for_each_yaml_doc_tape::<EE>(
            double_bom_dashes,
            DEFAULT_YAML_MAX_DEPTH,
            DuplicateKeyPolicy::Last,
            |tape| {
                dash_docs.push((
                    tape.nodes()[0].kind(),
                    tape.raw_bytes(tape.nodes()[0]).map(<[u8]>::to_vec),
                ));
                Ok(())
            },
        )
        .expect("double BOM followed by ---");
        assert_eq!(dash_docs.len(), 1);
        assert_eq!(dash_docs[0].0, Some(NK::String));
        assert_eq!(dash_docs[0].1.as_deref(), Some("\u{FEFF}---".as_bytes()));
        assert_yaml_zero_cst_matches_cst(double_bom_dashes, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(double_bom_dashes.to_vec()).unwrap())
                .expect("CST parse for double BOM followed by ---");
            assert_eq!(tree.render().as_slice(), double_bom_dashes);
        }

        let double_bom_dashes_map = b"\xEF\xBB\xBF\xEF\xBB\xBF---\na: 1\n";
        assert!(parse_yaml_to_tape(double_bom_dashes_map).is_err());
        assert!(validate_yaml(double_bom_dashes_map).is_err());
        assert_yaml_zero_cst_matches_cst(double_bom_dashes_map, DuplicateKeyPolicy::Last);

        let after_end_double_bom_dashes_map = b"a: 1\n...\n\xEF\xBB\xBF\xEF\xBB\xBF---\nb: 2\n";
        assert!(parse_yaml_to_tape(after_end_double_bom_dashes_map).is_err());
        assert!(validate_yaml(after_end_double_bom_dashes_map).is_err());
        assert_yaml_zero_cst_matches_cst(after_end_double_bom_dashes_map, DuplicateKeyPolicy::Last);

        let double_bom_dashes_key = b"\xEF\xBB\xBF\xEF\xBB\xBF--- : 1\n";
        let tape_bom_key =
            parse_yaml_to_tape(double_bom_dashes_key).expect("double BOM before --- mapping key");
        assert_eq!(tape_bom_key.nodes()[0].kind(), Some(NK::Object));
        assert_eq!(
            tape_bom_key.raw_bytes(tape_bom_key.nodes()[1]),
            Some("\u{FEFF}---".as_bytes())
        );
        assert_yaml_zero_cst_matches_cst(double_bom_dashes_key, DuplicateKeyPolicy::Last);

        let bom_then_end = b"\xEF\xBB\xBF...\n";
        let mut end_docs = 0usize;
        for_each_yaml_doc_tape::<EE>(
            bom_then_end,
            DEFAULT_YAML_MAX_DEPTH,
            DuplicateKeyPolicy::Last,
            |tape| {
                assert_eq!(tape.nodes()[0].kind(), Some(NK::Null));
                end_docs += 1;
                Ok(())
            },
        )
        .expect("BOM directly before ...");
        assert_eq!(end_docs, 1);
        assert_yaml_zero_cst_matches_cst(bom_then_end, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(bom_then_end.to_vec()).unwrap())
                .expect("CST parse for BOM directly before ...");
            assert_eq!(tree.render().as_slice(), bom_then_end);
        }
    }

    #[test]
    fn yaml_merge_duplicate_key_policies_preserve_intra_anchor_dups_under_all() {
        fn obj_entries(tape: &TreeTape<'_>, obj_idx: usize) -> Vec<(String, String)> {
            let nodes = tape.nodes();
            assert_eq!(nodes[obj_idx].kind(), Some(NK::Object));
            let end = obj_idx + nodes[obj_idx].n() as usize;
            let mut out = Vec::new();
            let mut ki = obj_idx + 1;
            while ki < end {
                let vi = tape.next_sibling(ki);
                assert!(vi < end);
                let key = core::str::from_utf8(tape.raw_bytes(nodes[ki]).unwrap())
                    .unwrap()
                    .into();
                let val = if nodes[vi].is_container() {
                    String::from("<container>")
                } else {
                    core::str::from_utf8(tape.raw_bytes(nodes[vi]).unwrap())
                        .unwrap()
                        .into()
                };
                out.push((key, val));
                ki = tape.next_sibling(vi);
            }
            out
        }

        fn find_child_obj(tape: &TreeTape<'_>, key: &[u8]) -> usize {
            let nodes = tape.nodes();
            let end = nodes[0].n() as usize;
            let mut ki = 1;
            while ki < end {
                let vi = tape.next_sibling(ki);
                if tape.raw_bytes(nodes[ki]) == Some(key) {
                    return vi;
                }
                ki = tape.next_sibling(vi);
            }
            panic!("missing key {:?}", core::str::from_utf8(key));
        }

        fn check_case(
            src: &[u8],
            policy: DuplicateKeyPolicy,
            target_key: Option<&[u8]>,
            expected: Option<&[(&str, &str)]>,
        ) {
            assert_yaml_zero_cst_matches_cst(src, policy);
            let lim = YamlProjectionLimits::for_source_len(src.len());
            let fast =
                parse_yaml_to_tape_with_limits_and_schema(src, policy, lim, YamlSchema::Core);
            match expected {
                None => {
                    assert!(
                        fast.is_err(),
                        "expected fast Err under {policy:?} for {:?}",
                        core::str::from_utf8(src)
                    );
                }
                Some(exp) => {
                    let exp_vec: Vec<(String, String)> = exp
                        .iter()
                        .map(|&(k, v)| (String::from(k), String::from(v)))
                        .collect();
                    let tape = fast.unwrap_or_else(|e| {
                        panic!(
                            "fast Ok expected under {policy:?} for {:?}: {e:?}",
                            core::str::from_utf8(src)
                        )
                    });
                    let obj_idx = target_key.map_or(0, |k| find_child_obj(&tape, k));
                    assert_eq!(
                        obj_entries(&tape, obj_idx),
                        exp_vec,
                        "fast entries mismatch under {policy:?} for {:?}",
                        core::str::from_utf8(src)
                    );
                }
            }

            #[cfg(feature = "cst")]
            {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
                let cst = project_yaml_document_tape_with_limits_and_schema(
                    &tree,
                    0,
                    policy,
                    lim,
                    YamlSchema::Core,
                );
                match expected {
                    None => assert!(
                        cst.is_err(),
                        "expected CST Err under {policy:?} for {:?}",
                        core::str::from_utf8(src)
                    ),
                    Some(exp) => {
                        let exp_vec: Vec<(String, String)> = exp
                            .iter()
                            .map(|&(k, v)| (String::from(k), String::from(v)))
                            .collect();
                        let (tape, _, _) = cst.unwrap_or_else(|e| {
                            panic!(
                                "CST Ok expected under {policy:?} for {:?}: {e:?}",
                                core::str::from_utf8(src)
                            )
                        });
                        let obj_idx = target_key.map_or(0, |k| find_child_obj(&tape, k));
                        assert_eq!(
                            obj_entries(&tape, obj_idx),
                            exp_vec,
                            "CST entries mismatch under {policy:?} for {:?}",
                            core::str::from_utf8(src)
                        );
                    }
                }
            }
        }

        // 1. Single anchor with duplicate keys merged into root.
        let single = b"base: &b\n  x: 1\n  x: 2\n<<: *b\n";
        check_case(
            single,
            DuplicateKeyPolicy::All,
            None,
            Some(&[("base", "<container>"), ("x", "1"), ("x", "2")]),
        );
        check_case(
            single,
            DuplicateKeyPolicy::Last,
            None,
            Some(&[("base", "<container>"), ("x", "2")]),
        );
        check_case(
            single,
            DuplicateKeyPolicy::First,
            None,
            Some(&[("base", "<container>"), ("x", "1")]),
        );
        check_case(single, DuplicateKeyPolicy::Refuse, None, None);

        // 2. Merge sequence `<<: [*a, *b]` where `*a` has duplicate `x` and `*b` has `x` and `y`.
        let seq = b"a: &a\n  x: 1\n  x: 2\nb: &b\n  x: 3\n  y: 4\n<<: [*a, *b]\n";
        check_case(
            seq,
            DuplicateKeyPolicy::All,
            None,
            Some(&[
                ("a", "<container>"),
                ("b", "<container>"),
                ("x", "1"),
                ("x", "2"),
                ("y", "4"),
            ]),
        );
        check_case(
            seq,
            DuplicateKeyPolicy::Last,
            None,
            Some(&[
                ("a", "<container>"),
                ("b", "<container>"),
                ("x", "2"),
                ("y", "4"),
            ]),
        );
        check_case(
            seq,
            DuplicateKeyPolicy::First,
            None,
            Some(&[
                ("a", "<container>"),
                ("b", "<container>"),
                ("x", "1"),
                ("y", "4"),
            ]),
        );
        check_case(seq, DuplicateKeyPolicy::Refuse, None, None);

        // Same anchor listed twice in sequence: second occurrence is shadowed by the first.
        let repeat_anchor = b"a: &a\n  x: 1\n  x: 2\nc:\n  <<: [*a, *a]\n";
        check_case(
            repeat_anchor,
            DuplicateKeyPolicy::All,
            Some(b"c"),
            Some(&[("x", "1"), ("x", "2")]),
        );

        // 3. Explicit outer key shadows anchor with duplicate `x` (both before and after `<<`).
        let shadow_before = b"a: &a\n  x: 1\n  x: 2\n  y: 3\nc:\n  x: 0\n  <<: *a\n";
        let shadow_after = b"a: &a\n  x: 1\n  x: 2\n  y: 3\nc:\n  <<: *a\n  x: 0\n";
        for policy in [
            DuplicateKeyPolicy::All,
            DuplicateKeyPolicy::Last,
            DuplicateKeyPolicy::First,
        ] {
            check_case(
                shadow_before,
                policy,
                Some(b"c"),
                Some(&[("x", "0"), ("y", "3")]),
            );
            check_case(
                shadow_after,
                policy,
                Some(b"c"),
                Some(&[("y", "3"), ("x", "0")]),
            );
        }
        check_case(shadow_before, DuplicateKeyPolicy::Refuse, Some(b"c"), None);
        check_case(shadow_after, DuplicateKeyPolicy::Refuse, Some(b"c"), None);

        // 4. Nested merge `<<: *b` where `*b` merges `*c` with duplicate `x`.
        let nested = b"c: &c\n  x: 1\n  x: 2\nb: &b\n  <<: *c\n  y: 3\nd:\n  <<: *b\n";
        check_case(
            nested,
            DuplicateKeyPolicy::All,
            Some(b"d"),
            Some(&[("y", "3"), ("x", "1"), ("x", "2")]),
        );
        check_case(
            nested,
            DuplicateKeyPolicy::Last,
            Some(b"d"),
            Some(&[("y", "3"), ("x", "2")]),
        );
        check_case(
            nested,
            DuplicateKeyPolicy::First,
            Some(b"d"),
            Some(&[("y", "3"), ("x", "1")]),
        );
        check_case(nested, DuplicateKeyPolicy::Refuse, Some(b"d"), None);

        // Nested merge followed by another merge mapping in a sequence: `*c`'s `x` shadows `*e`'s
        // `x`, while `*b`'s direct `y` shadows `*c`'s `y`.
        let nested_seq = b"c: &c\n  x: 1\n  x: 2\n  y: 99\nb: &b\n  <<: *c\n  y: 3\ne: &e\n  x: 88\n  z: 4\nd:\n  <<: [*b, *e]\n";
        check_case(
            nested_seq,
            DuplicateKeyPolicy::All,
            Some(b"d"),
            Some(&[("y", "3"), ("x", "1"), ("x", "2"), ("z", "4")]),
        );
        check_case(
            nested_seq,
            DuplicateKeyPolicy::Last,
            Some(b"d"),
            Some(&[("y", "3"), ("x", "2"), ("z", "4")]),
        );
        check_case(
            nested_seq,
            DuplicateKeyPolicy::First,
            Some(b"d"),
            Some(&[("y", "3"), ("x", "1"), ("z", "4")]),
        );
        check_case(nested_seq, DuplicateKeyPolicy::Refuse, Some(b"d"), None);

        // 5. Cross-anchor merge precedence without intra-mapping duplicates remains allowed under
        // `Refuse` across all policies.
        let clean_seq = b"a: &a\n  x: 1\nb: &b\n  x: 3\n  y: 4\nc:\n  <<: [*a, *b]\n";
        for policy in [
            DuplicateKeyPolicy::All,
            DuplicateKeyPolicy::Last,
            DuplicateKeyPolicy::First,
            DuplicateKeyPolicy::Refuse,
        ] {
            check_case(
                clean_seq,
                policy,
                Some(b"c"),
                Some(&[("x", "1"), ("y", "4")]),
            );
        }

        // 6. Inline merge mapping with duplicates (no aliases) works with `allow_aliases: false`
        // and still enforces `Refuse`.
        let inline_merge = b"<<: [{x: 1, x: 2}, {x: 3, y: 4}]\n";
        check_case(
            inline_merge,
            DuplicateKeyPolicy::All,
            None,
            Some(&[("x", "1"), ("x", "2"), ("y", "4")]),
        );
        check_case(
            inline_merge,
            DuplicateKeyPolicy::Last,
            None,
            Some(&[("x", "2"), ("y", "4")]),
        );
        check_case(
            inline_merge,
            DuplicateKeyPolicy::First,
            None,
            Some(&[("x", "1"), ("y", "4")]),
        );
        check_case(inline_merge, DuplicateKeyPolicy::Refuse, None, None);
        let no_alias = YamlProjectionLimits {
            allow_aliases: false,
            ..YamlProjectionLimits::for_source_len(inline_merge.len())
        };
        let no_alias_tape = parse_yaml_to_tape_with_limits_and_schema(
            inline_merge,
            DuplicateKeyPolicy::All,
            no_alias,
            YamlSchema::Core,
        )
        .expect("inline merge without aliases must succeed under allow_aliases: false");
        assert_eq!(
            obj_entries(&no_alias_tape, 0),
            alloc::vec![
                (String::from("x"), String::from("1")),
                (String::from("x"), String::from("2")),
                (String::from("y"), String::from("4")),
            ]
        );

        // 7. Expansion budget still bounds duplicate keys expanded from merged anchors under `All`.
        let mut many_dups = String::from("base: &b\n");
        for i in 0..32 {
            use core::fmt::Write;
            writeln!(many_dups, "  x: {i}").unwrap();
        }
        many_dups.push_str("<<: *b\n");
        let tight = YamlProjectionLimits {
            max_alias_nodes: 20,
            ..YamlProjectionLimits::for_source_len(many_dups.len())
        };
        assert!(
            parse_yaml_to_tape_with_limits_and_schema(
                many_dups.as_bytes(),
                DuplicateKeyPolicy::All,
                tight,
                YamlSchema::Core,
            )
            .is_err()
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(many_dups.into_bytes()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits_and_schema(
                    &tree,
                    0,
                    DuplicateKeyPolicy::All,
                    tight,
                    YamlSchema::Core,
                )
                .is_err()
            );
        }

        // 8. Complex keys with intra-anchor duplicates in merge sequence across all 4 policies.
        let complex_merge = b"a: &a\n  ? [1, 2]\n  : 1\n  ? [1, 2]\n  : 2\nb: &b\n  ? [1, 2]\n  : 3\n  y: 4\nc:\n  <<: [*a, *b]\n";
        check_case(
            complex_merge,
            DuplicateKeyPolicy::All,
            Some(b"c"),
            Some(&[("[1, 2]", "1"), ("[1, 2]", "2"), ("y", "4")]),
        );
        check_case(
            complex_merge,
            DuplicateKeyPolicy::Last,
            Some(b"c"),
            Some(&[("[1, 2]", "2"), ("y", "4")]),
        );
        check_case(
            complex_merge,
            DuplicateKeyPolicy::First,
            Some(b"c"),
            Some(&[("[1, 2]", "1"), ("y", "4")]),
        );
        check_case(complex_merge, DuplicateKeyPolicy::Refuse, Some(b"c"), None);

        // 9. Multiple `<<:` keys in one mapping where `*a` has duplicate `x` and `*b` has `x`/`y`.
        let multi_merge = b"a: &a\n  x: 1\n  x: 2\nb: &b\n  x: 3\n  y: 4\nc:\n  <<: *a\n  <<: *b\n";
        check_case(
            multi_merge,
            DuplicateKeyPolicy::All,
            Some(b"c"),
            Some(&[("x", "1"), ("x", "2"), ("y", "4")]),
        );
        check_case(
            multi_merge,
            DuplicateKeyPolicy::Last,
            Some(b"c"),
            Some(&[("x", "2"), ("y", "4")]),
        );
        check_case(
            multi_merge,
            DuplicateKeyPolicy::First,
            Some(b"c"),
            Some(&[("x", "1"), ("y", "4")]),
        );
        check_case(multi_merge, DuplicateKeyPolicy::Refuse, Some(b"c"), None);
    }

    #[test]
    fn yaml_merge_tags_nested_seq_shadowed_complex_key_and_seq_budget() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        // 1. Merge target containers validate tags and account for `max_expanded_tag_bytes`.
        for bad_merge_tag in [
            b"<<: !undef!tag {x: 1}\n".as_slice(),
            b"<<: !undef!tag [{x: 1}]\n".as_slice(),
            b"<<: [!undef!tag {x: 1}]\n".as_slice(),
        ] {
            assert_eq!(
                parse_yaml_to_tape(bad_merge_tag).unwrap_err(),
                EE::SyntaxError
            );
            assert_eq!(validate_yaml(bad_merge_tag).unwrap_err(), EE::SyntaxError);
            assert_yaml_zero_cst_matches_cst(bad_merge_tag, DuplicateKeyPolicy::Last);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_merge_tag.to_vec()).unwrap())
                    .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                    EE::SyntaxError
                );
            }
        }

        // Expanded tag `"tag:example.com,2000:app/foo"` is 28 bytes.
        for inline_tagged_merge in [
            b"%TAG !e! tag:example.com,2000:app/\n---\n<<: !e!foo {x: 1}\n".as_slice(),
            b"%TAG !e! tag:example.com,2000:app/\n---\n<<: !e!foo [{x: 1}]\n".as_slice(),
        ] {
            let exact = YamlProjectionLimits {
                max_expanded_tag_bytes: 28,
                ..YamlProjectionLimits::for_source_len(inline_tagged_merge.len())
            };
            let under = YamlProjectionLimits {
                max_expanded_tag_bytes: 27,
                ..exact
            };
            assert!(
                parse_yaml_to_tape_with_limits(
                    inline_tagged_merge,
                    DuplicateKeyPolicy::Last,
                    exact
                )
                .is_ok()
            );
            assert!(validate_yaml_with_limits(inline_tagged_merge, exact).is_ok());
            assert_eq!(
                parse_yaml_to_tape_with_limits(
                    inline_tagged_merge,
                    DuplicateKeyPolicy::Last,
                    under
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(inline_tagged_merge, under).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            #[cfg(feature = "cst")]
            {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(inline_tagged_merge.to_vec()).unwrap())
                        .expect("CST parse");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        exact,
                    )
                    .is_ok()
                );
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        under,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }

        // Tagged anchor expanded through `<<: *b` accounts for both anchor and merge expansion.
        let alias_tagged_merge =
            b"%TAG !e! tag:example.com,2000:app/\n---\nbase: &b !e!foo {x: 1}\nchild:\n  <<: *b\n";
        let exact_alias_tag = YamlProjectionLimits {
            max_expanded_tag_bytes: 56,
            ..YamlProjectionLimits::for_source_len(alias_tagged_merge.len())
        };
        let under_alias_tag = YamlProjectionLimits {
            max_expanded_tag_bytes: 55,
            ..exact_alias_tag
        };
        assert!(
            parse_yaml_to_tape_with_limits(
                alias_tagged_merge,
                DuplicateKeyPolicy::Last,
                exact_alias_tag,
            )
            .is_ok()
        );
        assert!(validate_yaml_with_limits(alias_tagged_merge, exact_alias_tag).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(
                alias_tagged_merge,
                DuplicateKeyPolicy::Last,
                under_alias_tag,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(alias_tagged_merge, under_alias_tag).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(alias_tagged_merge.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_alias_tag,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_alias_tag,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }

        // 2. Nested merge sequences via aliases are rejected while direct `<<: *s` stays valid.
        for bad_nested_seq in [
            b"s: &s [{x: 1}]\na:\n  <<: [*s]\n".as_slice(),
            b"s0: &s0 [{x: 1}]\ns1: &s1 [*s0]\na:\n  <<: [*s1]\n".as_slice(),
            b"s0: &s0 [{x: 1}]\ns1: &s1 [*s0]\na:\n  <<: *s1\n".as_slice(),
        ] {
            assert_eq!(
                parse_yaml_to_tape(bad_nested_seq).unwrap_err(),
                EE::SyntaxError
            );
            assert_eq!(validate_yaml(bad_nested_seq).unwrap_err(), EE::SyntaxError);
            assert_yaml_zero_cst_matches_cst(bad_nested_seq, DuplicateKeyPolicy::Last);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_nested_seq.to_vec()).unwrap())
                    .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                    EE::SyntaxError
                );
            }
        }

        let valid_seq_alias = b"s: &s [{x: 1}]\na:\n  <<: *s\n";
        assert!(parse_yaml_to_tape(valid_seq_alias).is_ok());
        assert!(validate_yaml(valid_seq_alias).is_ok());
        assert_yaml_zero_cst_matches_cst(valid_seq_alias, DuplicateKeyPolicy::Last);

        // Nested merge inside a merged map can itself merge a sequence.
        let valid_map_with_seq_merge =
            b"c: &c {x: 1}\nd: &d {y: 2}\nb: &b\n  <<: [*c, *d]\na:\n  <<: [*b]\n";
        assert!(parse_yaml_to_tape(valid_map_with_seq_merge).is_ok());
        assert!(validate_yaml(valid_map_with_seq_merge).is_ok());
        assert_yaml_zero_cst_matches_cst(valid_map_with_seq_merge, DuplicateKeyPolicy::Last);

        // 3. Shadowed tagged complex keys validate tags without double-charging valid keys.
        for bad_ckey in [
            b"? !undef!tag [1, 2]\n: 10\n? [1, 2]\n: 20\n".as_slice(),
            b"? [1, 2]\n: 10\n? !undef!tag [1, 2]\n: 20\n".as_slice(),
        ] {
            for policy in [
                DuplicateKeyPolicy::Last,
                DuplicateKeyPolicy::First,
                DuplicateKeyPolicy::Refuse,
                DuplicateKeyPolicy::All,
            ] {
                assert_eq!(
                    parse_yaml_to_tape_with_depth(bad_ckey, DEFAULT_YAML_MAX_DEPTH, policy)
                        .unwrap_err(),
                    EE::SyntaxError
                );
                assert_yaml_zero_cst_matches_cst(bad_ckey, policy);
                #[cfg(feature = "cst")]
                {
                    let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_ckey.to_vec()).unwrap())
                        .expect("CST parse");
                    assert_eq!(
                        project_yaml_document_tape(&tree, 0, policy).unwrap_err(),
                        EE::SyntaxError
                    );
                }
            }
            assert_eq!(validate_yaml(bad_ckey).unwrap_err(), EE::SyntaxError);
        }

        // Single valid tagged complex key at exact `max_expanded_tag_bytes` (28 bytes) must not
        // double-charge across `resolve_key_prepared` + `emit_complex_key`.
        let valid_tagged_ckey = b"%TAG !e! tag:example.com,2000:app/\n---\n? !e!foo [1, 2]\n: 10\n";
        let exact_ckey = YamlProjectionLimits {
            max_expanded_tag_bytes: 28,
            ..YamlProjectionLimits::for_source_len(valid_tagged_ckey.len())
        };
        let under_ckey = YamlProjectionLimits {
            max_expanded_tag_bytes: 27,
            ..exact_ckey
        };
        assert!(
            parse_yaml_to_tape_with_limits(valid_tagged_ckey, DuplicateKeyPolicy::Last, exact_ckey)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(valid_tagged_ckey, exact_ckey).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(valid_tagged_ckey, DuplicateKeyPolicy::Last, under_ckey)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(valid_tagged_ckey, under_ckey).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(valid_tagged_ckey.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_ckey,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_ckey,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }

        // Shadowed valid tagged complex key still accounts toward `max_expanded_tag_bytes`.
        let shadowed_valid_ckey =
            b"%TAG !e! tag:example.com,2000:app/\n---\n? !e!foo [1, 2]\n: 10\n? [1, 2]\n: 20\n";
        let exact_shadow = YamlProjectionLimits {
            max_expanded_tag_bytes: 28,
            ..YamlProjectionLimits::for_source_len(shadowed_valid_ckey.len())
        };
        let under_shadow = YamlProjectionLimits {
            max_expanded_tag_bytes: 27,
            ..exact_shadow
        };
        assert!(
            parse_yaml_to_tape_with_limits(
                shadowed_valid_ckey,
                DuplicateKeyPolicy::Last,
                exact_shadow,
            )
            .is_ok()
        );
        assert_eq!(
            parse_yaml_to_tape_with_limits(
                shadowed_valid_ckey,
                DuplicateKeyPolicy::Last,
                under_shadow,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(shadowed_valid_ckey.to_vec()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_shadow,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }

        // 4. Tight `max_alias_nodes` pre-check on large merge sequence `<<: [*a, *a, ...]`, plus
        // exact item-count boundary parity between `FastBackend` and `CstBackend`.
        let mut big_merge_seq = String::from("a: &a {x: 1}\nb:\n  <<: [");
        for i in 0..2048 {
            if i > 0 {
                big_merge_seq.push_str(", ");
            }
            big_merge_seq.push_str("*a");
        }
        big_merge_seq.push_str("]\n");
        let tight_seq = YamlProjectionLimits {
            max_alias_nodes: 8,
            ..YamlProjectionLimits::for_source_len(big_merge_seq.len())
        };
        assert_eq!(
            parse_yaml_to_tape_with_limits(
                big_merge_seq.as_bytes(),
                DuplicateKeyPolicy::Last,
                tight_seq,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(big_merge_seq.as_bytes(), tight_seq).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(big_merge_seq.into_bytes()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    tight_seq,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }

        let boundary_seq = b"<<: [{}, {}, {}]\n";
        let exact_nodes = YamlProjectionLimits {
            max_alias_nodes: 4,
            ..YamlProjectionLimits::for_source_len(boundary_seq.len())
        };
        let under_nodes = YamlProjectionLimits {
            max_alias_nodes: 3,
            ..exact_nodes
        };
        assert!(
            parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, exact_nodes)
                .is_ok()
        );
        assert_eq!(
            parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, under_nodes)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(boundary_seq.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_nodes,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_nodes,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }

        // 5. `seq_items_exceed` pre-check hitting `rem_by_bytes` (`max_alias_bytes < max_alias_nodes * NODE_COST_BYTES`).
        let exact_bytes = YamlProjectionLimits {
            max_alias_nodes: 100,
            max_alias_bytes: 4 * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(boundary_seq.len())
        };
        let under_bytes = YamlProjectionLimits {
            max_alias_bytes: 4 * NODE_COST_BYTES - 1,
            ..exact_bytes
        };
        assert!(
            parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, exact_bytes)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(boundary_seq, exact_bytes).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(boundary_seq, DuplicateKeyPolicy::Last, under_bytes)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(boundary_seq, under_bytes).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(boundary_seq.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_bytes,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_bytes,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
        let mut big_bytes_seq = String::from("a: &a {x: 1}\nb:\n  <<: [");
        for i in 0..2048 {
            if i > 0 {
                big_bytes_seq.push_str(", ");
            }
            big_bytes_seq.push_str("*a");
        }
        big_bytes_seq.push_str("]\n");
        let tight_bytes_seq = YamlProjectionLimits {
            max_alias_nodes: 100_000,
            max_alias_bytes: 8 * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(big_bytes_seq.len())
        };
        assert_eq!(
            parse_yaml_to_tape_with_limits(
                big_bytes_seq.as_bytes(),
                DuplicateKeyPolicy::Last,
                tight_bytes_seq,
            )
            .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(big_bytes_seq.as_bytes(), tight_bytes_seq).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(big_bytes_seq.into_bytes()).unwrap())
                .expect("CST parse");
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    tight_bytes_seq,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
    }

    #[test]
    fn yaml_complex_key_nested_tags_aliases_and_shadowed_values_validated() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        // 1. Nested tags and aliases inside complex keys must be validated across all entry points.
        for bad_nested_ckey in [
            b"? [!undef!tag 1]\n: 10\n".as_slice(),
            b"? {a: !undef!tag 1}\n: 10\n".as_slice(),
            b"? [*missing]\n: 10\n".as_slice(),
            b"? [!!int 'bad']\n: 10\n".as_slice(),
            b"? {<<: *missing}\n: 10\n".as_slice(),
        ] {
            assert_eq!(
                parse_yaml_to_tape(bad_nested_ckey).unwrap_err(),
                EE::SyntaxError,
                "parse_yaml_to_tape must reject {:?}",
                core::str::from_utf8(bad_nested_ckey)
            );
            assert_eq!(
                validate_yaml(bad_nested_ckey).unwrap_err(),
                EE::SyntaxError,
                "validate_yaml must reject {:?}",
                core::str::from_utf8(bad_nested_ckey)
            );
            assert_yaml_zero_cst_matches_cst(bad_nested_ckey, DuplicateKeyPolicy::Last);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_nested_ckey.to_vec()).unwrap())
                    .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                    EE::SyntaxError
                );
            }
        }

        // Nested complex-key tags charge `max_expanded_tag_bytes` once (28 + 28 == 56).
        let nested_ckey_tags =
            b"%TAG !e! tag:example.com,2000:app/\n---\n? [!e!foo 1, !e!bar 2]\n: 10\n";
        let exact_56 = YamlProjectionLimits {
            max_expanded_tag_bytes: 56,
            ..YamlProjectionLimits::for_source_len(nested_ckey_tags.len())
        };
        let under_28 = YamlProjectionLimits {
            max_expanded_tag_bytes: 28,
            ..exact_56
        };
        let under_55 = YamlProjectionLimits {
            max_expanded_tag_bytes: 55,
            ..exact_56
        };
        assert!(
            parse_yaml_to_tape_with_limits(nested_ckey_tags, DuplicateKeyPolicy::Last, exact_56)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(nested_ckey_tags, exact_56).is_ok());
        for under in [under_28, under_55] {
            assert_eq!(
                parse_yaml_to_tape_with_limits(nested_ckey_tags, DuplicateKeyPolicy::Last, under)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(nested_ckey_tags, under).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(nested_ckey_tags.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_56,
                )
                .is_ok()
            );
            for under in [under_28, under_55] {
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        under,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }

        // 2. Shadowed mapping values (direct and inline merge) must still validate tags & aliases.
        for bad_shadow in [
            b"a: !undef!tag 1\na: 2\n".as_slice(),
            b"a: *missing\na: 2\n".as_slice(),
            b"a: &x !undef!tag 1\na: 2\n".as_slice(),
            b"a: !!int 'bad'\na: 2\n".as_slice(),
            b"a: 1\n<<: {a: !undef!tag 2}\n".as_slice(),
            b"a: 1\n<<: {a: *missing}\n".as_slice(),
            b"<<: {a: !undef!tag 1, a: 2}\n".as_slice(),
            b"<<: [{a: 1}, {a: *missing}]\n".as_slice(),
        ] {
            assert_eq!(
                parse_yaml_to_tape(bad_shadow).unwrap_err(),
                EE::SyntaxError,
                "parse_yaml_to_tape must reject shadowed {:?}",
                core::str::from_utf8(bad_shadow)
            );
            assert_eq!(
                validate_yaml(bad_shadow).unwrap_err(),
                EE::SyntaxError,
                "validate_yaml must reject shadowed {:?}",
                core::str::from_utf8(bad_shadow)
            );
            assert_yaml_zero_cst_matches_cst(bad_shadow, DuplicateKeyPolicy::Last);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_shadow.to_vec()).unwrap())
                    .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                    EE::SyntaxError
                );
            }
        }

        // Under `First`, later shadowed entries must also be validated.
        for bad_first in [
            b"a: 1\na: !undef!tag 2\n".as_slice(),
            b"a: 1\na: *missing\n".as_slice(),
        ] {
            assert_eq!(
                parse_yaml_to_tape_with_depth(
                    bad_first,
                    DEFAULT_YAML_MAX_DEPTH,
                    DuplicateKeyPolicy::First,
                )
                .unwrap_err(),
                EE::SyntaxError
            );
            assert_yaml_zero_cst_matches_cst(bad_first, DuplicateKeyPolicy::First);
        }

        // Valid anchor defined inside a shadowed mapping value remains lexically resolvable.
        let shadowed_anchor = b"a: &x 1\na: 2\nb: *x\n";
        let tape = parse_yaml_to_tape(shadowed_anchor).expect("shadowed anchor valid");
        assert_eq!(tape.container_len(0), Some(2));
        assert_eq!(tape.raw_bytes(tape.nodes()[2]), Some(b"2".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[4]), Some(b"1".as_slice()));
        assert!(validate_yaml(shadowed_anchor).is_ok());
        assert_yaml_zero_cst_matches_cst(shadowed_anchor, DuplicateKeyPolicy::Last);
    }

    #[test]
    fn yaml_alias_key_and_complex_key_single_charging() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        // 1. Alias-to-scalar key charges expanded tag bytes ONCE on alias use (28 + 28 == 56).
        let alias_scalar_key =
            b"%TAG !e! tag:example.com,2000:app/\n---\na: &k !e!foo x\nb: { *k : 1 }\n";
        let exact_56 = YamlProjectionLimits {
            max_expanded_tag_bytes: 56,
            ..YamlProjectionLimits::for_source_len(alias_scalar_key.len())
        };
        let under_55 = YamlProjectionLimits {
            max_expanded_tag_bytes: 55,
            ..exact_56
        };
        assert!(
            parse_yaml_to_tape_with_limits(alias_scalar_key, DuplicateKeyPolicy::Last, exact_56)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(alias_scalar_key, exact_56).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(alias_scalar_key, DuplicateKeyPolicy::Last, under_55)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(alias_scalar_key, under_55).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_yaml_zero_cst_matches_cst(alias_scalar_key, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(alias_scalar_key.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_56,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_55,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }

        // 1b. Expanded alias-to-scalar key matches expanded alias-to-scalar value node & byte cost:
        //     direct `m` resolves `*k`/`*v` (1 node + 3B `foo`), then `b: *m` expands `&m` (1)
        //     + alias hop (1) + target `foo` (1 + 3B) + sibling `1`/`x` (1 + 1B) = 5 nodes + 7B.
        for parity_src in [
            b"a: &k foo\nm: &m { *k : 1 }\nb: *m\n".as_slice(),
            b"a: &v foo\nm: &m { x : *v }\nb: *m\n".as_slice(),
        ] {
            let exact_nodes = YamlProjectionLimits {
                max_alias_nodes: 5,
                max_alias_bytes: 5 * NODE_COST_BYTES + 7,
                ..YamlProjectionLimits::for_source_len(parity_src.len())
            };
            let under_nodes = YamlProjectionLimits {
                max_alias_nodes: 4,
                ..exact_nodes
            };
            let under_bytes = YamlProjectionLimits {
                max_alias_bytes: exact_nodes.max_alias_bytes - 1,
                ..exact_nodes
            };
            assert!(
                parse_yaml_to_tape_with_limits(parity_src, DuplicateKeyPolicy::Last, exact_nodes)
                    .is_ok()
            );
            assert!(validate_yaml_with_limits(parity_src, exact_nodes).is_ok());
            assert_eq!(
                parse_yaml_to_tape_with_limits(parity_src, DuplicateKeyPolicy::Last, under_nodes)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                parse_yaml_to_tape_with_limits(parity_src, DuplicateKeyPolicy::Last, under_bytes)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(parity_src.to_vec()).unwrap())
                    .expect("CST parse");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        exact_nodes,
                    )
                    .is_ok()
                );
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        under_nodes,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        under_bytes,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }

        // 2. Alias-to-complex key charges `repr.len()` ONCE:
        //    *k hop (1) + [1, 2, 3, 4] subtree (1 seq + 4 scalars = 5) = 6 nodes * 256B + 12B = 1548B.
        let alias_ckey = b"a: &k [1, 2, 3, 4]\nb: { *k : 1 }\n";
        let exact_ckey_bytes = 6 * NODE_COST_BYTES + b"[1, 2, 3, 4]".len();
        let exact_alias_ckey = YamlProjectionLimits {
            max_alias_bytes: exact_ckey_bytes,
            ..YamlProjectionLimits::for_source_len(alias_ckey.len())
        };
        let under_alias_ckey = YamlProjectionLimits {
            max_alias_bytes: exact_ckey_bytes - 1,
            ..exact_alias_ckey
        };
        assert!(
            parse_yaml_to_tape_with_limits(alias_ckey, DuplicateKeyPolicy::Last, exact_alias_ckey)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(alias_ckey, exact_alias_ckey).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(alias_ckey, DuplicateKeyPolicy::Last, under_alias_ckey)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(alias_ckey, under_alias_ckey).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_yaml_zero_cst_matches_cst(alias_ckey, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            let tree = parse_yaml_cst(SourceBuf::from_utf8(alias_ckey.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_alias_ckey,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_alias_ckey,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
        }

        // 3. Merged complex key also charges `repr.len()` ONCE:
        //    *m (1) + &m (1) + entry (1) + [1, 2, 3, 4] subtree (5) + value `1` (1) = 9 nodes * 256B
        //    + repr `[1, 2, 3, 4]` (12B) + value `1` (1B) = 2317B.
        let merged_ckey = b"a: &m\n  ? [1, 2, 3, 4]\n  : 1\nb:\n  <<: *m\n";
        let exact_merged_bytes = 9 * NODE_COST_BYTES + b"[1, 2, 3, 4]".len() + 1;
        let exact_merged = YamlProjectionLimits {
            max_alias_bytes: exact_merged_bytes,
            ..YamlProjectionLimits::for_source_len(merged_ckey.len())
        };
        let under_merged = YamlProjectionLimits {
            max_alias_bytes: exact_merged_bytes - 1,
            ..exact_merged
        };
        assert!(
            parse_yaml_to_tape_with_limits(merged_ckey, DuplicateKeyPolicy::Last, exact_merged)
                .is_ok()
        );
        assert!(validate_yaml_with_limits(merged_ckey, exact_merged).is_ok());
        assert_eq!(
            parse_yaml_to_tape_with_limits(merged_ckey, DuplicateKeyPolicy::Last, under_merged)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_eq!(
            validate_yaml_with_limits(merged_ckey, under_merged).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded)
        );
        assert_yaml_zero_cst_matches_cst(merged_ckey, DuplicateKeyPolicy::Last);
        #[cfg(feature = "cst")]
        {
            use crate::model::cst::editor::BatchEditor;
            let tree = parse_yaml_cst(SourceBuf::from_utf8(merged_ckey.to_vec()).unwrap())
                .expect("CST parse");
            assert!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    exact_merged,
                )
                .is_ok()
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(
                    &tree,
                    0,
                    DuplicateKeyPolicy::Last,
                    under_merged,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );

            let alias_facts_at = |facts: &TreeFacts, src: &[u8], idx: u32| -> Vec<Vec<u8>> {
                facts
                    .facts_for(idx)
                    .iter()
                    .filter_map(|e| match e.kind {
                        FK::YamlAlias(sp) => facts.resolve_span(sp, src).map(<[u8]>::to_vec),
                        _ => None,
                    })
                    .collect()
            };

            // 4. Single-hop direct alias key records `FK::YamlAlias` and `TapeProvenance::YamlAlias`.
            let single_tree =
                parse_yaml_cst(SourceBuf::from_utf8(alias_scalar_key.to_vec()).unwrap())
                    .expect("CST parse");
            let (stape, sfacts, sprov) =
                project_yaml_document_tape(&single_tree, 0, DuplicateKeyPolicy::Last).unwrap();
            let sfacts = sfacts.expect("facts present");
            // 0: root, 1: "a", 2: "x", 3: "b", 4: { *k: 1 }, 5: key "x" (*k), 6: 1
            assert_eq!(stape.raw_bytes(stape.nodes()[5]), Some(b"x".as_slice()));
            assert_eq!(alias_facts_at(&sfacts, stape.src(), 5), vec![b"k".to_vec()]);
            assert!(matches!(
                sprov[5],
                TapeProvenance::YamlAlias {
                    alias_site,
                    anchor_node,
                } if alias_bytes(&single_tree, alias_site) == Some(b"k")
                    && anchor_bytes(&single_tree, anchor_node) == Some(b"k")
            ));

            // 5. Chained alias keys `&x -> &y -> *y` record `FK::YamlAlias` in hop order
            //    (`["y", "x"]`) and `TapeProvenance::YamlAlias` pointing to the first hop.
            let chain_src = b"a: &x foo\nb: *x\nc: { *y : 1 }\n";
            let mut chain_tree = parse_yaml_cst(SourceBuf::from_utf8(chain_src.to_vec()).unwrap())
                .expect("CST parse");
            let alias_x = (0..chain_tree.nodes().len() as u32)
                .map(NodeId)
                .find(|&n| {
                    chain_tree.is_kind(n, SK::YAML_ALIAS)
                        && alias_bytes(&chain_tree, n) == Some(b"x")
                })
                .expect("*x alias present");
            let alias_y = (0..chain_tree.nodes().len() as u32)
                .map(NodeId)
                .find(|&n| {
                    chain_tree.is_kind(n, SK::YAML_ALIAS)
                        && alias_bytes(&chain_tree, n) == Some(b"y")
                })
                .expect("*y alias present");
            BatchEditor::run(&mut chain_tree, |ed| {
                let anc_y = ed.alloc_synth_token(TK::ANCHOR, 0, b"&y", &[], &[])?;
                ed.push_child(alias_x, ChildId::token(anc_y)?);
                Ok(())
            })
            .expect("attach &y anchor to *x");
            let (ctape, cfacts, cprov) =
                project_yaml_document_tape(&chain_tree, 0, DuplicateKeyPolicy::Last).unwrap();
            let cfacts = cfacts.expect("facts present");
            // 0: root, 1: "a", 2: "foo", 3: "b", 4: "foo" (*x), 5: "c", 6: { *y: 1 }, 7: key "foo", 8: 1
            assert_eq!(ctape.raw_bytes(ctape.nodes()[7]), Some(b"foo".as_slice()));
            assert_eq!(
                alias_facts_at(&cfacts, ctape.src(), 7),
                vec![b"y".to_vec(), b"x".to_vec()]
            );
            assert_eq!(
                cprov[7],
                TapeProvenance::YamlAlias {
                    alias_site: alias_y,
                    anchor_node: alias_x,
                }
            );

            // 6. Shadowed alias keys leak zero `FK::YamlAlias` facts under `Last` and `First`.
            for (src, policy) in [
                (
                    b"a: &k foo\nb: { *k : 1, foo : 2 }\n".as_slice(),
                    DuplicateKeyPolicy::Last,
                ),
                (
                    b"a: &k foo\nb: { foo : 1, *k : 2 }\n".as_slice(),
                    DuplicateKeyPolicy::First,
                ),
            ] {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
                let (tape, facts, _) = project_yaml_document_tape(&tree, 0, policy).unwrap();
                if let Some(facts) = facts {
                    for idx in 0..tape.nodes().len() as u32 {
                        assert!(
                            alias_facts_at(&facts, tape.src(), idx).is_empty(),
                            "shadowed alias key leaked FK::YamlAlias at tape node {idx}"
                        );
                    }
                }
            }

            // 7. Direct alias key gets `TapeProvenance::YamlAlias` while merged alias key gets
            //    `TapeProvenance::YamlInherited` (both alias merge and inline merge).
            let merged_alias_key = b"a: &k foo\nm: &m { *k : 1 }\nb:\n  <<: *m\n";
            let mtree = parse_yaml_cst(SourceBuf::from_utf8(merged_alias_key.to_vec()).unwrap())
                .expect("CST parse");
            let (mtape, mfacts, mprov) =
                project_yaml_document_tape(&mtree, 0, DuplicateKeyPolicy::Last).unwrap();
            let mfacts = mfacts.expect("facts present");
            // 0: root, 1: "a", 2: "foo", 3: "m", 4: { *k: 1 }, 5: key "foo" (direct *k), 6: 1,
            // 7: "b", 8: { <<: *m }, 9: key "foo" (merged *k), 10: 1
            assert_eq!(mtape.raw_bytes(mtape.nodes()[5]), Some(b"foo".as_slice()));
            assert_eq!(alias_facts_at(&mfacts, mtape.src(), 5), vec![b"k".to_vec()]);
            assert!(matches!(mprov[5], TapeProvenance::YamlAlias { .. }));
            assert_eq!(mtape.raw_bytes(mtape.nodes()[9]), Some(b"foo".as_slice()));
            assert_eq!(alias_facts_at(&mfacts, mtape.src(), 9), vec![b"k".to_vec()]);
            assert!(matches!(mprov[9], TapeProvenance::YamlInherited { .. }));

            let inline_merged_alias_key = b"a: &k foo\nb:\n  <<: { *k : 1 }\n";
            let itree =
                parse_yaml_cst(SourceBuf::from_utf8(inline_merged_alias_key.to_vec()).unwrap())
                    .expect("CST parse");
            let (itape, ifacts, iprov) =
                project_yaml_document_tape(&itree, 0, DuplicateKeyPolicy::Last).unwrap();
            let ifacts = ifacts.expect("facts present");
            // 0: root, 1: "a", 2: "foo", 3: "b", 4: { <<: { *k: 1 } }, 5: key "foo", 6: 1
            assert_eq!(itape.raw_bytes(itape.nodes()[5]), Some(b"foo".as_slice()));
            assert_eq!(alias_facts_at(&ifacts, itape.src(), 5), vec![b"k".to_vec()]);
            assert!(matches!(iprov[5], TapeProvenance::YamlInherited { .. }));
        }
    }

    #[test]
    fn yaml_inline_merge_nested_shadowed_values_validated() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        // Nested shadowed values, nested inline merges, and sequences inside inline direct merges
        // must validate tags, scalar schema, and aliases across all entry points.
        for bad_inline in [
            b"<<:\n  x:\n    y: *missing\n    y: 2\n".as_slice(),
            b"<<:\n  x:\n    y: !undef!tag 1\n    y: 2\n".as_slice(),
            b"<<:\n  x:\n    y: !!int 'bad'\n    y: 2\n".as_slice(),
            b"<<:\n  x:\n    y: 1\n    <<: { y: *missing }\n".as_slice(),
            b"<<:\n  x:\n    <<: { y: *missing, y: 2 }\n".as_slice(),
            b"<<:\n  x:\n    - y: *missing\n      y: 2\n".as_slice(),
            b"<<:\n  x:\n    - y: !undef!tag 1\n      y: 2\n".as_slice(),
        ] {
            assert_eq!(
                parse_yaml_to_tape(bad_inline).unwrap_err(),
                EE::SyntaxError,
                "parse_yaml_to_tape must reject {:?}",
                core::str::from_utf8(bad_inline)
            );
            assert_eq!(
                validate_yaml(bad_inline).unwrap_err(),
                EE::SyntaxError,
                "validate_yaml must reject {:?}",
                core::str::from_utf8(bad_inline)
            );
            assert_yaml_zero_cst_matches_cst(bad_inline, DuplicateKeyPolicy::Last);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(bad_inline.to_vec()).unwrap())
                    .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                    EE::SyntaxError
                );
            }
        }

        // Under `First`, later shadowed entries nested inside inline merges are also validated.
        for bad_first in [
            b"<<:\n  x:\n    y: 1\n    y: *missing\n".as_slice(),
            b"<<:\n  x:\n    y: 1\n    y: !undef!tag 2\n".as_slice(),
            b"<<:\n  x:\n    - y: 1\n      y: *missing\n".as_slice(),
        ] {
            assert_eq!(
                parse_yaml_to_tape_with_depth(
                    bad_first,
                    DEFAULT_YAML_MAX_DEPTH,
                    DuplicateKeyPolicy::First,
                )
                .unwrap_err(),
                EE::SyntaxError
            );
            assert_yaml_zero_cst_matches_cst(bad_first, DuplicateKeyPolicy::First);
        }

        // `max_expanded_tag_bytes` exact 28 vs under 27 on shadowed tags inside inline merges,
        // and no double-charging when crossing an alias boundary (`InlineInherited -> Inherited`).
        for tag_case in [
            b"%TAG !e! tag:example.com,2000:app/\n---\n<<:\n  x:\n    y: !e!foo 1\n    y: 2\n"
                .as_slice(),
            b"%TAG !e! tag:example.com,2000:app/\n---\na: &a\n  <<:\n    x:\n      y: !e!foo 1\n      y: 2\nb: *a\n"
                .as_slice(),
            b"%TAG !e! tag:example.com,2000:app/\n---\na: &a\n  y: !e!foo 1\n  y: 2\nb:\n  <<:\n    x: *a\n"
                .as_slice(),
            b"%TAG !e! tag:example.com,2000:app/\n---\na: &a\n  y: !e!foo 1\n  y: 2\nb:\n  <<:\n    x:\n      <<: *a\n"
                .as_slice(),
        ] {
            let exact_28 = YamlProjectionLimits {
                max_expanded_tag_bytes: 28,
                ..YamlProjectionLimits::for_source_len(tag_case.len())
            };
            let under_27 = YamlProjectionLimits {
                max_expanded_tag_bytes: 27,
                ..exact_28
            };
            assert!(
                parse_yaml_to_tape_with_limits(tag_case, DuplicateKeyPolicy::Last, exact_28)
                    .is_ok(),
                "exact 28 must pass for {:?}",
                core::str::from_utf8(tag_case)
            );
            assert!(validate_yaml_with_limits(tag_case, exact_28).is_ok());
            assert_eq!(
                parse_yaml_to_tape_with_limits(tag_case, DuplicateKeyPolicy::Last, under_27)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(tag_case, under_27).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(tag_case.to_vec()).unwrap())
                    .expect("CST parse");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        exact_28,
                    )
                    .is_ok()
                );
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        under_27,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }

        // Nested inline-merged entries inherit `TapeProvenance::YamlInherited` (not `Direct`)
        // and suppress `FK::YamlAnchor` on inherited descendants.
        #[cfg(feature = "cst")]
        {
            let nested_inline_anchor = b"<<:\n  x: &a\n    y: 1\n";
            let tree = parse_yaml_cst(SourceBuf::from_utf8(nested_inline_anchor.to_vec()).unwrap())
                .expect("CST parse");
            let (tape, facts, prov) =
                project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap();
            let facts = facts.expect("facts present");
            // 0: root, 1: key "x", 2: val &a { y: 1 }, 3: key "y", 4: val 1
            assert_eq!(tape.nodes().len(), 5);
            assert!(matches!(prov[0], TapeProvenance::Direct(_)));
            assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"x".as_slice()));
            assert_eq!(tape.raw_bytes(tape.nodes()[3]), Some(b"y".as_slice()));
            assert_eq!(tape.raw_bytes(tape.nodes()[4]), Some(b"1".as_slice()));
            for (idx, p) in prov.iter().enumerate().take(5).skip(1) {
                assert!(
                    matches!(p, TapeProvenance::YamlInherited { .. }),
                    "expected YamlInherited provenance at tape node {idx}, got {p:?}",
                );
            }
            for idx in 0..tape.nodes().len() as u32 {
                assert!(
                    !facts
                        .facts_for(idx)
                        .iter()
                        .any(|e| matches!(e.kind, FK::YamlAnchor(_))),
                    "unexpected FK::YamlAnchor emitted at tape node {idx}"
                );
            }
        }
    }

    #[test]
    fn yaml_validate_subtree_depth_and_map_budget_precheck() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        // (a) Tighter projection `max_depth` than CST parse depth on shadowed values & complex keys.
        #[cfg(feature = "cst")]
        for (src, exact_depth) in [
            (b"a: [[[[1]]]]\na: 2\n".as_slice(), 5usize),
            (b"a: {b: {c: {d: 1}}}\na: 2\n".as_slice(), 4usize),
            (b"? [[[1]]]\n: 2\n".as_slice(), 4usize),
            (b"? {x: {y: 1}}\n: 2\n".as_slice(), 3usize),
        ] {
            let tree =
                parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
            let exact = YamlProjectionLimits {
                max_depth: exact_depth,
                ..YamlProjectionLimits::for_source_len(src.len())
            };
            let under = YamlProjectionLimits {
                max_depth: exact_depth - 1,
                ..exact
            };
            assert!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, exact)
                    .is_ok(),
                "exact depth {exact_depth} must pass for {:?}",
                core::str::from_utf8(src)
            );
            assert_eq!(
                project_yaml_document_tape_with_limits(&tree, 0, DuplicateKeyPolicy::Last, under)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded),
                "depth {} must fail for {:?}",
                exact_depth - 1,
                core::str::from_utf8(src)
            );
        }

        // (b) `ProjKind::Map` `stack.len() + 2 > rem` pre-check on alias-to-large-map complex key.
        let mut big_map = String::from("a: &big {");
        for i in 0..200 {
            if i > 0 {
                big_map.push_str(", ");
            }
            use core::fmt::Write;
            let _ = write!(big_map, "k{i}: {i}");
        }
        big_map.push_str("}\nb: { *big : 1 }\n");
        for tight in [
            YamlProjectionLimits {
                max_alias_nodes: 10,
                ..YamlProjectionLimits::for_source_len(big_map.len())
            },
            YamlProjectionLimits {
                max_alias_nodes: 100_000,
                max_alias_bytes: 8 * NODE_COST_BYTES,
                ..YamlProjectionLimits::for_source_len(big_map.len())
            },
        ] {
            assert_eq!(
                parse_yaml_to_tape_with_limits(
                    big_map.as_bytes(),
                    DuplicateKeyPolicy::Last,
                    tight,
                )
                .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(big_map.as_bytes(), tight).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            #[cfg(feature = "cst")]
            {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(big_map.as_bytes().to_vec()).unwrap())
                        .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        tight,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }

        // Exact node boundaries on `RawMapEntry::Entry` (`stack.len() + 2 > rem`) and
        // `RawMapEntry::Merge` (`stack.len() + 1 > rem`) inside alias-to-map complex keys.
        for (src, exact_nodes) in [
            // *m (1) + map (1) + 3 entries * 2 (6) = 8
            (
                b"a: &m {k0: 0, k1: 1, k2: 2}\nb: { *m : 1 }\n".as_slice(),
                8,
            ),
            // a's merge {} (1) + *m (1) + map (1) + k0: 0 (2) + merge val {} (1) = 6
            (b"a: &m {<<: {}, k0: 0}\nb: { *m : 1 }\n".as_slice(), 6),
        ] {
            let exact = YamlProjectionLimits {
                max_alias_nodes: exact_nodes,
                ..YamlProjectionLimits::for_source_len(src.len())
            };
            let under = YamlProjectionLimits {
                max_alias_nodes: exact_nodes - 1,
                ..exact
            };
            assert!(parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, exact).is_ok());
            assert!(validate_yaml_with_limits(src, exact).is_ok());
            assert_eq!(
                parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, under).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(src, under).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            #[cfg(feature = "cst")]
            {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        exact,
                    )
                    .is_ok()
                );
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        under,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }
    }

    #[cfg(feature = "cst")]
    #[test]
    fn yaml_self_referential_merge_materialize_rejected() {
        use crate::formats::yaml::cst::YamlCstAdapter;
        use crate::model::cst::driver::{CstEditDriver, EditStep};

        let mut tree =
            parse_yaml_cst(SourceBuf::from_utf8(b"a: &m\n  b:\n    <<: *m\n".to_vec()).unwrap())
                .unwrap();
        let target_map = (0..tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| tree.is_kind(n, SK::MAPPING) && tree.node_has_flag(n, NF::MERGED_MAP))
            .expect("merged child mapping present");
        let source_entry = tree.parent_of(target_map);
        assert!(tree.is_kind(source_entry, SK::ENTRY));
        assert!(tree.is_ancestor_of(source_entry, target_map));

        let adapter = YamlCstAdapter::default();
        let mut unshared = Vec::new();
        assert_eq!(
            adapter.resolve_step_mut(
                &mut tree,
                target_map,
                EditStep::Key("b"),
                true,
                &mut unshared,
            ),
            Err(EE::SyntaxError)
        );
        assert!(unshared.is_empty());

        assert_eq!(
            adapter.resolve_provenance_mut(
                &mut tree,
                TapeProvenance::YamlInherited {
                    target_map,
                    source_node: source_entry,
                },
                true,
                &mut unshared,
            ),
            Err(EE::SyntaxError)
        );
        assert!(unshared.is_empty());
    }

    #[cfg(feature = "cst")]
    #[test]
    fn yaml_self_referential_alias_unshare_rejected() {
        use crate::formats::yaml::cst::YamlCstAdapter;
        use crate::model::cst::driver::{CstEditDriver, EditStep, MutationKind};

        let mut tree =
            parse_yaml_cst(SourceBuf::from_utf8(b"a: &a [*a]\n".to_vec()).unwrap()).unwrap();
        let seq = (0..tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| tree.is_kind(n, SK::SEQUENCE))
            .expect("anchored sequence present");
        let alias = (0..tree.nodes().len() as u32)
            .map(NodeId)
            .find(|&n| tree.is_kind(n, SK::YAML_ALIAS))
            .expect("alias node present");

        // 1. `prepare_mutation` rejects self-referential alias with `EE::SyntaxError`.
        let mut unshared = Vec::new();
        assert_eq!(
            super::super::anchors::prepare_mutation(
                &mut tree,
                ChildId::node(alias).unwrap(),
                MutationKind::ValueReplace,
                true,
                &mut unshared,
            ),
            Err(EE::SyntaxError)
        );
        assert!(unshared.is_empty());

        // 2. `resolve_step_mut` (backing `resolve_step_for_edit`) rejects with `EE::SyntaxError`.
        let adapter = YamlCstAdapter::default();
        assert_eq!(
            adapter.resolve_step_mut(&mut tree, alias, EditStep::Index(0), true, &mut unshared),
            Err(EE::SyntaxError)
        );
        assert!(unshared.is_empty());

        // 3. `resolve_provenance_mut` (backing `resolve_provenance_for_edit`) rejects with `EE::SyntaxError`.
        assert_eq!(
            adapter.resolve_provenance_mut(
                &mut tree,
                TapeProvenance::YamlAlias {
                    alias_site: alias,
                    anchor_node: seq,
                },
                true,
                &mut unshared,
            ),
            Err(EE::SyntaxError)
        );
        assert!(unshared.is_empty());
    }

    #[test]
    fn yaml_chained_merge_sequence_queued_target_budget() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        // 1. Exact-budget acceptance with both `MergeTask::PopAlias` and `MergeTask::PopContainer`
        //    live on the merge stack while checking the inner merge sequence.
        //    - `m1` direct merge: seq (1) + `{}` (1) + `{}` (1) = 3 nodes
        //    - `r` merge: outer seq (1) + `*m1` (1) + `m1` (1) + merge entry (1)
        //      + inner seq (1) + `{}` (1) + `{}` (1) + outer `{}` (1) = 8 nodes
        //    Total exact budget = 11 nodes.
        for (src, exact_nodes) in [
            (
                b"m1: &m1\n  <<: [{}, {}]\nr:\n  <<: [*m1, {}]\n".as_slice(),
                11usize,
            ),
            // Inline chained merge sequence without aliases:
            // outer seq (1) + map (1) + merge entry (1) + inner seq (1) + 3 empty maps (3) = 7.
            (b"<<: [{<<: [{}, {}]}, {}]\n".as_slice(), 7usize),
        ] {
            let exact = YamlProjectionLimits {
                max_alias_nodes: exact_nodes,
                max_alias_bytes: exact_nodes * NODE_COST_BYTES,
                ..YamlProjectionLimits::for_source_len(src.len())
            };
            let under_nodes = YamlProjectionLimits {
                max_alias_nodes: exact_nodes - 1,
                ..exact
            };
            let under_bytes = YamlProjectionLimits {
                max_alias_bytes: exact_nodes * NODE_COST_BYTES - 1,
                ..exact
            };
            assert!(
                parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, exact).is_ok(),
                "exact budget {exact_nodes} must pass for {:?}",
                core::str::from_utf8(src)
            );
            assert!(validate_yaml_with_limits(src, exact).is_ok());
            for under in [under_nodes, under_bytes] {
                assert_eq!(
                    parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, under)
                        .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
                assert_eq!(
                    validate_yaml_with_limits(src, under).unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
            #[cfg(feature = "cst")]
            {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("CST parse");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        exact,
                    )
                    .is_ok()
                );
                for under in [under_nodes, under_bytes] {
                    assert_eq!(
                        project_yaml_document_tape_with_limits(
                            &tree,
                            0,
                            DuplicateKeyPolicy::Last,
                            under,
                        )
                        .unwrap_err(),
                        EE::Limit(CstLimitError::NodeLimitExceeded)
                    );
                }
            }
        }

        // 2. Chained merge sequences under a small `max_alias_nodes` cap must reject early as
        //    soon as `pending_targets + seq_items > remaining_expansion_nodes()`.
        let mut chained = String::from("<<: ");
        let depth = 8usize;
        let width = 20usize;
        for _ in 0..depth {
            chained.push_str("[{<<: ");
        }
        chained.push_str("[{}");
        for _ in 1..width {
            chained.push_str(", {}");
        }
        chained.push(']');
        for _ in 0..depth {
            chained.push('}');
            for _ in 1..width {
                chained.push_str(", {}");
            }
            chained.push(']');
        }
        chained.push('\n');

        let tight = YamlProjectionLimits {
            max_alias_nodes: 30,
            ..YamlProjectionLimits::for_source_len(chained.len())
        };
        let tight_bytes = YamlProjectionLimits {
            max_alias_nodes: 100_000,
            max_alias_bytes: 30 * NODE_COST_BYTES,
            ..YamlProjectionLimits::for_source_len(chained.len())
        };
        for lim in [tight, tight_bytes] {
            assert_eq!(
                parse_yaml_to_tape_with_limits(chained.as_bytes(), DuplicateKeyPolicy::Last, lim)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(chained.as_bytes(), lim).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            #[cfg(feature = "cst")]
            {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(chained.as_bytes().to_vec()).unwrap())
                        .expect("CST parse");
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        lim,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }
    }

    #[cfg(feature = "cst")]
    #[test]
    fn yaml_self_referential_merge_delete_no_partial_mutation() {
        use crate::formats::yaml::cst::YamlCstAdapter;
        use crate::model::cst::driver::{CstEditDriver, MutationKind};

        let cases: &[&[u8]] = &[
            b"a: &a\n  y: 2\n  b:\n    x: 1\n    <<: *a\n  x: 99\n",
            b"a: &a\n  y: 2\n  b:\n    x: 1\n    <<: *a\n  x: 99\nc: *a\n",
            b"d: &d 1\na: &a\n  y: 2\n  b:\n    x: *d\n    <<: *a\n  x: 99\nc: *a\n",
        ];
        for &src in cases {
            let mut tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).unwrap();
            let orig_bytes = tree.render();
            let orig_nodes = tree.nodes().len();

            let b_map = (0..tree.nodes().len() as u32)
                .map(NodeId)
                .find(|&n| tree.is_kind(n, SK::MAPPING) && tree.node_has_flag(n, NF::MERGED_MAP))
                .expect("merged mapping `b` present");
            let bx_entry = tree
                .children_of(b_map)
                .iter()
                .filter_map(|c| c.as_node())
                .find(|&n| tree.is_kind(n, SK::ENTRY))
                .expect("direct `x` entry present in `b`");

            let adapter = YamlCstAdapter::default();
            let mut unshared = Vec::new();
            assert_eq!(
                adapter.prepare_mutation(
                    &mut tree,
                    ChildId::node(bx_entry).unwrap(),
                    MutationKind::DeleteEntry,
                    true,
                    &mut unshared,
                ),
                Err(EE::SyntaxError),
                "expected SyntaxError for {:?}",
                core::str::from_utf8(src),
            );
            assert!(
                unshared.is_empty(),
                "expected no unshare events for {:?}, got {unshared:?}",
                core::str::from_utf8(src),
            );
            assert_eq!(
                tree.render(),
                orig_bytes,
                "CST output must remain completely unmodified on failed self-referential merge delete"
            );
            assert_eq!(
                tree.nodes().len(),
                orig_nodes,
                "CST node table must remain completely unmodified"
            );
        }
    }

    #[test]
    fn yaml_ancestor_cycle_precedes_alias_limits() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        let check_syntax_err = |src: &[u8], limits: YamlProjectionLimits| {
            assert_eq!(
                parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, limits).unwrap_err(),
                EE::SyntaxError,
                "parse_yaml_to_tape_with_limits must return SyntaxError for {:?}",
                core::str::from_utf8(src),
            );
            assert_eq!(
                validate_yaml_with_limits(src, limits).unwrap_err(),
                EE::SyntaxError,
                "validate_yaml_with_limits must return SyntaxError for {:?}",
                core::str::from_utf8(src),
            );
            assert_eq!(
                for_each_yaml_doc_tape_with_limits::<EE>(
                    src,
                    DuplicateKeyPolicy::Last,
                    limits,
                    |_| Ok(()),
                )
                .unwrap_err(),
                EE::SyntaxError,
                "for_each_yaml_doc_tape_with_limits must return SyntaxError for {:?}",
                core::str::from_utf8(src),
            );
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
                    .expect("cyclic YAML syntax must parse into CST");
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        limits,
                    )
                    .unwrap_err(),
                    EE::SyntaxError,
                    "project_yaml_document_tape_with_limits must return SyntaxError for {:?}",
                    core::str::from_utf8(src),
                );
            }
        };

        // Nested self-merge cycles must report SyntaxError rather than exhausting alias budgets.
        for &src in &[
            b"a: &r\n  b:\n    <<: *r\n".as_slice(),
            b"a: &r\n  b:\n    <<: [*r]\n".as_slice(),
            b"a: &r\n  b:\n    - <<: *r\n".as_slice(),
        ] {
            let default_limits = YamlProjectionLimits::for_source_len(src.len());
            let tight_limits = YamlProjectionLimits {
                max_alias_nodes: 3,
                max_alias_depth: 1,
                ..default_limits
            };
            check_syntax_err(src, default_limits);
            check_syntax_err(src, tight_limits);
        }

        // Valid single-hop alias merges (direct and sequence form) succeed under max_alias_depth=1.
        for &src in &[
            b"a: &a {x: 1}\nb:\n  <<: *a\n".as_slice(),
            b"a: &a {x: 1}\nb:\n  <<: [*a]\n".as_slice(),
        ] {
            let single_hop_limits = YamlProjectionLimits {
                max_alias_depth: 1,
                ..YamlProjectionLimits::for_source_len(src.len())
            };
            assert!(
                parse_yaml_to_tape_with_limits(src, DuplicateKeyPolicy::Last, single_hop_limits)
                    .is_ok(),
                "single-hop merge must pass under max_alias_depth=1 for {:?}",
                core::str::from_utf8(src),
            );
            assert!(validate_yaml_with_limits(src, single_hop_limits).is_ok());
            assert!(
                for_each_yaml_doc_tape_with_limits::<EE>(
                    src,
                    DuplicateKeyPolicy::Last,
                    single_hop_limits,
                    |_| Ok(()),
                )
                .is_ok()
            );
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
                    .expect("valid single-hop YAML must parse into CST");
                assert!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        single_hop_limits,
                    )
                    .is_ok()
                );
            }
        }

        // Non-alias merge nesting depth remains strictly bounded under max_alias_depth=1.
        let deep_inline_merge = b"<<: {<<: {<<: {x: 1}}}\n";
        let depth_one = YamlProjectionLimits {
            max_alias_depth: 1,
            ..YamlProjectionLimits::for_source_len(deep_inline_merge.len())
        };
        assert_eq!(
            parse_yaml_to_tape_with_limits(deep_inline_merge, DuplicateKeyPolicy::Last, depth_one,)
                .unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded),
        );
        assert_eq!(
            validate_yaml_with_limits(deep_inline_merge, depth_one).unwrap_err(),
            EE::Limit(CstLimitError::NodeLimitExceeded),
        );

        // Tight-budget value-alias cycle must report SyntaxError before hitting node/depth limits.
        let value_cycle = b"a: &r\n  k1: 1\n  k2: 2\n  k3: 3\n  b: *r\n";
        let tight = YamlProjectionLimits {
            max_alias_nodes: 3,
            max_alias_depth: 1,
            ..YamlProjectionLimits::for_source_len(value_cycle.len())
        };
        check_syntax_err(value_cycle, tight);
    }

    #[test]
    fn yaml_tag_directive_whitespace_guard() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        let reserved = b"%TAGFOO bar\n---\na: 1\n";
        let real_space = b"%TAG !e! tag:example.com,2000:\n---\na: 1\n";
        let real_tab = b"%TAG\t!e!\ttag:example.com,2000:\n---\na: 1\n";
        let zero_tags = YamlProjectionLimits {
            max_tag_handles: 0,
            ..YamlProjectionLimits::for_source_len(real_space.len())
        };

        let tape =
            parse_yaml_to_tape_with_limits(reserved, DuplicateKeyPolicy::Last, zero_tags).unwrap();
        assert_eq!(tape.container_len(0), Some(1));
        assert_eq!(tape.raw_bytes(tape.nodes()[1]), Some(b"a".as_slice()));
        assert_eq!(tape.raw_bytes(tape.nodes()[2]), Some(b"1".as_slice()));
        assert!(
            parse_yaml_to_tape_with_limits(reserved, DuplicateKeyPolicy::Refuse, zero_tags).is_ok()
        );
        assert!(validate_yaml_with_limits(reserved, zero_tags).is_ok());
        assert!(
            validate_yaml_refuse_dups_with_limits_offset(reserved, zero_tags, YamlSchema::Core)
                .is_ok()
        );
        #[cfg(feature = "cst")]
        {
            let tree =
                parse_yaml_cst(SourceBuf::from_utf8(reserved.to_vec()).unwrap()).expect("CST");
            let (ctape, _, _) = project_yaml_document_tape_with_limits(
                &tree,
                0,
                DuplicateKeyPolicy::Last,
                zero_tags,
            )
            .unwrap();
            assert_eq!(ctape.container_len(0), Some(1));
            assert_eq!(ctape.raw_bytes(ctape.nodes()[2]), Some(b"1".as_slice()));
        }

        for real_tag in [real_space.as_slice(), real_tab.as_slice()] {
            assert_eq!(
                parse_yaml_to_tape_with_limits(real_tag, DuplicateKeyPolicy::Last, zero_tags)
                    .unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_with_limits(real_tag, zero_tags).unwrap_err(),
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            assert_eq!(
                validate_yaml_refuse_dups_with_limits_offset(real_tag, zero_tags, YamlSchema::Core)
                    .unwrap_err()
                    .err,
                EE::Limit(CstLimitError::NodeLimitExceeded)
            );
            #[cfg(feature = "cst")]
            {
                let tree =
                    parse_yaml_cst(SourceBuf::from_utf8(real_tag.to_vec()).unwrap()).expect("CST");
                assert_eq!(
                    project_yaml_document_tape_with_limits(
                        &tree,
                        0,
                        DuplicateKeyPolicy::Last,
                        zero_tags,
                    )
                    .unwrap_err(),
                    EE::Limit(CstLimitError::NodeLimitExceeded)
                );
            }
        }
    }

    #[test]
    fn yaml_cyclic_and_non_cyclic_complex_alias_keys() {
        use crate::formats::yaml::cst::validate_yaml_with_limits;

        let cyclic_cases: &[&[u8]] = &[
            b"a: &r\n  *r : 1\n",
            b"a: &r\n  ? *r\n  : 1\n",
            b"a: &r { *r : 1 }\n",
            b"a: &r\n  b:\n    *r : 1\n",
            b"a: &r\n  - *r : 1\n",
            b"a: &r\n  <<: { *r : 1 }\n",
            b"a:\n  <<: &m\n    *m : 1\n",
            b"a:\n  <<: &s\n    - *s : 1\n",
            b"a: &r\n  ? [*r]\n  : 1\n",
            b"? &k [*k]\n: 1\n",
            b"a: &a\n  b: &b\n    *a : 1\n  b: 2\n  *b : 3\n",
        ];
        for &src in cyclic_cases {
            let limits = YamlProjectionLimits::for_source_len(src.len());
            assert_eq!(
                parse_yaml_to_tape(src).unwrap_err(),
                EE::SyntaxError,
                "parse_yaml_to_tape must reject cyclic alias key {:?}",
                core::str::from_utf8(src)
            );
            assert_eq!(
                parse_yaml_to_tape_with_depth(
                    src,
                    DEFAULT_YAML_MAX_DEPTH,
                    DuplicateKeyPolicy::Refuse,
                )
                .unwrap_err(),
                EE::SyntaxError,
                "parse_yaml_to_tape(Refuse) must reject {:?}",
                core::str::from_utf8(src)
            );
            assert_eq!(
                validate_yaml(src).unwrap_err(),
                EE::SyntaxError,
                "validate_yaml must reject {:?}",
                core::str::from_utf8(src)
            );
            assert_eq!(
                validate_yaml_with_limits(src, limits).unwrap_err(),
                EE::SyntaxError
            );
            assert_eq!(
                validate_yaml_refuse_dups_with_limits_offset(src, limits, YamlSchema::Core)
                    .unwrap_err()
                    .err,
                EE::SyntaxError
            );
            assert_eq!(
                for_each_yaml_doc_tape::<EE>(
                    src,
                    DEFAULT_YAML_MAX_DEPTH,
                    DuplicateKeyPolicy::Last,
                    |_| Ok(()),
                )
                .unwrap_err(),
                EE::SyntaxError
            );
            assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
            #[cfg(feature = "cst")]
            {
                let tree = parse_yaml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap())
                    .expect("cyclic alias key syntax must parse into CST");
                assert_eq!(
                    project_yaml_document_tape(&tree, 0, DuplicateKeyPolicy::Last).unwrap_err(),
                    EE::SyntaxError,
                    "CstBackend must reject {:?}",
                    core::str::from_utf8(src)
                );
            }
        }
        // Unspaced `*r: 1` (colon glued into anchor name) also rejects across all entry points.
        for &src in &[
            b"a: &r\n  *r: 1\n".as_slice(),
            b"a: &r\n  b:\n    *r: 1\n".as_slice(),
        ] {
            assert_eq!(parse_yaml_to_tape(src).unwrap_err(), EE::SyntaxError);
            assert_eq!(validate_yaml(src).unwrap_err(), EE::SyntaxError);
            assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
        }

        // Non-cyclic complex alias keys (sibling, shadowed anchor name, complex-key anchor
        // referenced by its own value, and DAG reuse) must succeed identically across all
        // backends.
        for &(src, expected_key, expected_val) in &[
            (
                b"k: &k {x: 1}\nm:\n  *k : 2\n".as_slice(),
                b"{x: 1}".as_slice(),
                b"2".as_slice(),
            ),
            (
                b"k: &k {x: 1}\nm: { *k : 2 }\n".as_slice(),
                b"{x: 1}".as_slice(),
                b"2".as_slice(),
            ),
            (
                b"k: &k {x: 1}\nm:\n  ? *k\n  : 2\n".as_slice(),
                b"{x: 1}".as_slice(),
                b"2".as_slice(),
            ),
            (
                b"m:\n  a: &k {x: 1}\n  *k : 2\n".as_slice(),
                b"{x: 1}".as_slice(),
                b"2".as_slice(),
            ),
            (
                b"a: &r\n  x: &r {k: 1}\n  *r : 2\n".as_slice(),
                b"{k: 1}".as_slice(),
                b"2".as_slice(),
            ),
            (
                b"k: &k {x: 1}\nm:\n  ? [*k, *k]\n  : 2\n".as_slice(),
                b"[*k, *k]".as_slice(),
                b"2".as_slice(),
            ),
        ] {
            let limits = YamlProjectionLimits::for_source_len(src.len());
            let tape = parse_yaml_to_tape(src).expect("non-cyclic complex alias key must pass");
            let nodes = tape.nodes();
            assert!(
                nodes.windows(2).any(|w| {
                    tape.raw_bytes(w[0]) == Some(expected_key)
                        && tape.raw_bytes(w[1]) == Some(expected_val)
                }),
                "expected ({:?} => {:?}) in tape for {:?}",
                core::str::from_utf8(expected_key),
                core::str::from_utf8(expected_val),
                core::str::from_utf8(src),
            );
            assert!(validate_yaml(src).is_ok());
            assert!(
                validate_yaml_refuse_dups_with_limits_offset(src, limits, YamlSchema::Core).is_ok()
            );
            assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Last);
            assert_yaml_zero_cst_matches_cst(src, DuplicateKeyPolicy::Refuse);
        }

        let key_anchor_self_val = b"m:\n  ? &k [1, 2]\n  : *k\n";
        assert!(parse_yaml_to_tape(key_anchor_self_val).is_ok());
        assert!(validate_yaml(key_anchor_self_val).is_ok());
        assert_yaml_zero_cst_matches_cst(key_anchor_self_val, DuplicateKeyPolicy::Last);
    }
}
