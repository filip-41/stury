//! YAML 1.2 `TreeTape`, `TreeFacts`, and `TapeProvenance` projector with explicit heap state
//! stacks, zero-copy `Cow` scalar decoding, small-mapping linear dedup, alias/merge-key
//! resolution, cycle detection, and byte-weighted expansion budgets.
//!
//! Both the lossless CST projector ([`project_yaml_document_tape_with_limits`]) and the zero-CST
//! fast path ([`parse_yaml_to_tape`], [`for_each_yaml_doc_tape`], [`validate_yaml_docs_fast`])
//! share one monomorphized [`Projector`] state machine parameterized by [`YamlBackend`].

#![forbid(unsafe_code)]

use alloc::borrow::Cow;
use alloc::collections::BTreeMap;
use alloc::{vec, vec::Vec};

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
pub(super) const MAX_EXPANDED_TAG_BYTES: usize = 16 * 1024 * 1024;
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
        RK::Complex(b) => hash_bytes(b.as_slice(), seed ^ 0x5555_6666_7777_8888),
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
fn rk_byte_len(rk: &RK<'_>) -> usize {
    match rk {
        RK::Null | RK::Bool(_) => 0,
        RK::Int(b) | RK::Float(b) | RK::String(b) => b.len(),
        RK::Complex(b) => b.len(),
    }
}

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

#[derive(Debug, Clone, Copy)]
enum ProvCtx {
    Direct,
    Alias(u32, u32),
    Inherited(u32, u32),
}

enum RawMapEntry {
    Entry { entry: u32, key: u32, val: u32 },
    Merge { entry: u32, val: Option<u32> },
}

struct PreparedScalar<'a, M> {
    nid: u32,
    off: u64,
    raw: &'a [u8],
    style: YSS,
    val: YSV<'a>,
    meta: M,
}

enum PreparedKey<'a, M> {
    Scalar(PreparedScalar<'a, M>),
    Node(u32),
}

struct MapEntry<'a, M> {
    entry: u32,
    val: u32,
    rk: Option<RK<'a>>,
    prepared: Option<PreparedKey<'a, M>>,
    keep: bool,
}

enum EmitTask<'a, M> {
    Node(u32, NR, ProvCtx),
    PreparedKey(Option<u32>, PreparedScalar<'a, M>, ProvCtx),
    TokenComments(u32),
    RegisterAnchors(u32),
    ExpandMerge(u32, u32, u32, ProvCtx),
    PopMergeFrame,
    CloseContainer(u64, NK),
    PopAlias,
}

enum MergeTask {
    Target(u32, usize),
    PopAlias,
}

type RawScalarParts<'a, M> = (u64, &'a [u8], YSS, usize, M);

trait YamlBackend<'a>: Sized {
    type Tree: Copy;
    type ScalarMeta;
    const HAS_FACTS: bool = false;

    fn tree(&self) -> Self::Tree;
    fn hash_seed(&self) -> u64;
    fn root_node(&self) -> Result<u32, EE>;
    fn tag_handles(&self) -> &BTreeMap<&'a str, &'a str>;
    fn node_kind(tree: Self::Tree, nid: u32) -> Result<ProjKind, EE>;
    fn anchor_bytes(tree: Self::Tree, nid: u32) -> Option<&'a [u8]>;
    fn alias_name_bytes(tree: Self::Tree, nid: u32) -> Result<&'a [u8], EE>;
    fn tag_str(tree: Self::Tree, nid: u32) -> Result<Option<&'a str>, EE>;
    fn scalar_raw_len(tree: Self::Tree, nid: u32) -> usize;
    fn scalar_parts(tree: Self::Tree, nid: u32)
    -> Result<RawScalarParts<'a, Self::ScalarMeta>, EE>;
    fn map_len(tree: Self::Tree, nid: u32) -> usize;
    fn map_entry_at(tree: Self::Tree, nid: u32, idx: usize) -> Result<Option<RawMapEntry>, EE>;
    fn seq_len(tree: Self::Tree, nid: u32) -> usize;
    fn seq_item_at(tree: Self::Tree, nid: u32, idx: usize) -> Option<(Option<u32>, u32)>;
    fn visit_subtree_anchors(tree: Self::Tree, root: u32, f: impl FnMut(&'a [u8], u32));
    fn canonical_complex_key(
        tree: Self::Tree,
        nid: u32,
        max_bytes: Option<usize>,
    ) -> Result<Cow<'a, [u8]>, EE>;
    fn alias_direct_pos(&mut self, entry: u32, kn: u32) -> u32;
    fn timeline(&self) -> Option<&AnchorTimeline<'a>>;
    fn on_container_header(&mut self, nid: u32, ctx: ProvCtx) -> Result<(u64, u64), EE>;

    #[inline(always)]
    fn is_synth(_: &Self::ScalarMeta) -> bool {
        false
    }
    #[inline(always)]
    fn set_header_comment(_: &mut Self::ScalarMeta, _: Option<(usize, usize)>) {}
    #[inline(always)]
    fn merge_anchor_root(_merge_entry: u32, mv: u32) -> u32 {
        mv
    }
    #[inline(always)]
    fn push_dropped_anchors(entry: u32, val: u32, stack: &mut Vec<EmitTask<'a, Self::ScalarMeta>>) {
        stack.push(EmitTask::RegisterAnchors(entry));
        stack.push(EmitTask::RegisterAnchors(val));
    }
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
    anchors: BTreeMap<&'a [u8], u32>,
    dup_policy: DuplicateKeyPolicy,
    limits: YamlProjectionLimits,
    schema: YamlSchema,
    hash_seed: u64,
    depth: usize,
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
            anchors: BTreeMap::new(),
            dup_policy,
            limits,
            schema,
            hash_seed,
            depth: 0,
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
            dup_entry: None,
        }
    }

    #[inline(always)]
    fn enter_depth(&mut self) -> Result<(), EE> {
        charge_budget(&mut self.depth, 1, self.limits.max_depth)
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

    #[inline(always)]
    fn register_anchor_of(&mut self, nid: u32) {
        if let Some(name) = B::anchor_bytes(self.backend.tree(), nid) {
            self.anchors.insert(name, nid);
        }
    }

    fn register_subtree_anchors(&mut self, root: u32) {
        B::visit_subtree_anchors(self.backend.tree(), root, |name, nid| {
            self.anchors.insert(name, nid);
        });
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

    fn lookup_anchor_at(
        &self,
        alias_nid: u32,
        direct_pos: Option<u32>,
    ) -> Result<(&'a [u8], u32), EE> {
        let name = B::alias_name_bytes(self.backend.tree(), alias_nid)?;
        let target = if let Some(pos) = direct_pos {
            self.backend
                .timeline()
                .and_then(|tl| tl.latest_before(name, pos))
                .ok_or(EE::SyntaxError)?
        } else {
            self.anchors.get(name).copied().ok_or(EE::SyntaxError)?
        };
        Ok((name, target))
    }

    fn push_alias_target(&mut self, target: u32) -> Result<(), EE> {
        if self.expanding.len() >= self.limits.max_alias_depth {
            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
        }
        if self.expanding.contains(&target) {
            return Err(EE::SyntaxError);
        }
        self.expanding.push(target);
        Ok(())
    }

    fn prepare_scalar(&mut self, nid: u32) -> Result<PreparedScalar<'a, B::ScalarMeta>, EE> {
        let (off, raw, style, parent_indent, mut meta) = B::scalar_parts(self.backend.tree(), nid)?;
        let (decoded, header_comment) = decode_scalar_token_cow(raw, style, parent_indent)?;
        let tag = self.resolve_tag(nid)?;
        let val = resolve_yaml_scalar_with_schema(decoded, style, tag.as_deref(), self.schema)?;
        B::set_header_comment(&mut meta, header_comment);
        Ok(PreparedScalar {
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
        if charge {
            self.charge_expansion_bytes(B::scalar_raw_len(self.backend.tree(), nid))?;
        }
        let sc = self.prepare_scalar(nid)?;
        let rk = RK::from_scalar(&sc.val);
        if charge {
            let dec_len = rk_byte_len(&rk);
            if dec_len > sc.raw.len() {
                self.charge_expansion_bytes(dec_len - sc.raw.len())?;
            }
        }
        Ok((rk, sc))
    }

    fn emit_prepared_scalar(
        &mut self,
        sc: PreparedScalar<'a, B::ScalarMeta>,
        role: NR,
        ctx: ProvCtx,
    ) -> Result<(), EE> {
        if matches!(ctx, ProvCtx::Direct) {
            self.register_anchor_of(sc.nid);
        } else {
            self.charge_expansion_bytes(sc.raw.len())?;
        }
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

    fn emit_complex_key(&mut self, nid: u32, ctx: ProvCtx) -> Result<(), EE> {
        self.resolve_tag(nid)?;
        let is_direct = matches!(ctx, ProvCtx::Direct);
        if is_direct {
            self.register_subtree_anchors(nid);
        }
        let budget = (!is_direct).then(|| {
            self.limits
                .max_alias_bytes
                .saturating_sub(self.expanded_bytes)
        });
        let repr = B::canonical_complex_key(self.backend.tree(), nid, budget)?;
        if !is_direct {
            self.charge_expansion_bytes(repr.len())?;
        }
        self.backend.on_push_prov(nid, ctx)?;
        let fl = if repr.is_ascii() {
            tape_flags::PURE_ASCII
        } else {
            0
        };
        let act = self
            .sink
            .on_scalar_bytes(self.regs, &repr, NK::String, NR::Key, fl);
        self.check_act(act)
    }

    fn resolve_key_prepared(
        &mut self,
        key_nid: u32,
        expanded: bool,
        direct_pos: Option<u32>,
    ) -> Result<(RK<'a>, PreparedKey<'a, B::ScalarMeta>), EE> {
        let tree = self.backend.tree();
        if B::node_kind(tree, key_nid)? == ProjKind::Scalar {
            let (rk, sc) = self.prepare_key_scalar(key_nid, expanded)?;
            return Ok((rk, PreparedKey::Scalar(sc)));
        }
        let (mut cur, saved_exp_len, mut via_alias) = (key_nid, self.expanding.len(), false);
        let res = (|| -> Result<RK<'a>, EE> {
            loop {
                let charge = expanded || via_alias;
                match B::node_kind(tree, cur)? {
                    ProjKind::Scalar => return Ok(self.prepare_key_scalar(cur, charge)?.0),
                    ProjKind::Alias => {
                        self.charge_expansion_node(0)?;
                        let (_, target) = self.lookup_anchor_at(cur, direct_pos)?;
                        self.push_alias_target(target)?;
                        via_alias = true;
                        cur = target;
                    }
                    ProjKind::Seq | ProjKind::Map => {
                        let budget = charge.then(|| {
                            self.limits
                                .max_alias_bytes
                                .saturating_sub(self.expanded_bytes)
                        });
                        let repr = B::canonical_complex_key(tree, cur, budget)?;
                        if charge {
                            self.charge_expansion_bytes(repr.len())?;
                        }
                        return Ok(RK::Complex(repr.into_owned()));
                    }
                }
            }
        })();
        self.expanding.truncate(saved_exp_len);
        Ok((res?, PreparedKey::Node(key_nid)))
    }

    #[inline(always)]
    fn push_prepared_entry(
        stack: &mut Vec<EmitTask<'a, B::ScalarMeta>>,
        comment_nid: Option<u32>,
        prepared: PreparedKey<'a, B::ScalarMeta>,
        vn: u32,
        ctx: ProvCtx,
    ) {
        match prepared {
            PreparedKey::Scalar(key) => stack.push(EmitTask::PreparedKey(comment_nid, key, ctx)),
            PreparedKey::Node(kn) => {
                if B::HAS_FACTS
                    && let Some(cn) = comment_nid
                {
                    stack.push(EmitTask::TokenComments(cn));
                }
                stack.push(EmitTask::Node(kn, NR::Key, ctx));
            }
        }
        stack.push(EmitTask::Node(vn, NR::Value, ctx));
    }

    fn push_mapping_tasks(
        &mut self,
        nid: u32,
        ctx: ProvCtx,
        stack: &mut Vec<EmitTask<'a, B::ScalarMeta>>,
    ) -> Result<(), EE> {
        let is_direct = matches!(ctx, ProvCtx::Direct);
        self.resolve_tag(nid)?;
        if is_direct {
            self.register_anchor_of(nid);
        }
        let (lo, close_off) = self.backend.on_container_header(nid, ctx)?;
        let mut direct = core::mem::take(&mut self.scratch_direct);
        let mut slots = core::mem::take(&mut self.scratch_hash_slots);
        direct.clear();

        let tree = self.backend.tree();
        let res: Result<(), EE> = (|| {
            let mut has_any_merge = false;
            for idx in 0..B::map_len(tree, nid) {
                let Some(item) = B::map_entry_at(tree, nid, idx)? else {
                    continue;
                };
                match item {
                    RawMapEntry::Merge { entry, val } => {
                        has_any_merge = true;
                        direct.push(MapEntry {
                            entry,
                            val: val.ok_or(EE::InvalidTarget)?,
                            rk: None,
                            prepared: None,
                            keep: true,
                        });
                    }
                    RawMapEntry::Entry { entry, key, val } => {
                        let direct_pos = (is_direct && B::node_kind(tree, key)? == ProjKind::Alias)
                            .then(|| self.backend.alias_direct_pos(entry, key));
                        let (rk, prepared) =
                            self.resolve_key_prepared(key, !is_direct, direct_pos)?;
                        direct.push(MapEntry {
                            entry,
                            val,
                            rk: Some(rk),
                            prepared: Some(prepared),
                            keep: true,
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
                    if is_direct {
                        B::push_dropped_anchors(entry.entry, entry.val, stack);
                    } else {
                        self.charge_expansion_node(0)?;
                    }
                    continue;
                }
                if let Some(prepared) = entry.prepared.take() {
                    let cn = B::HAS_FACTS.then_some(entry.entry);
                    Self::push_prepared_entry(stack, cn, prepared, entry.val, ctx);
                } else {
                    stack.push(EmitTask::ExpandMerge(nid, entry.entry, entry.val, ctx));
                }
            }
            stack[mark..].reverse();
            Ok(())
        })();
        direct.clear();
        (self.scratch_direct, self.scratch_hash_slots) = (direct, slots);
        res
    }

    fn collect_merge_entries(
        &mut self,
        root_target: u32,
        out: &mut Vec<MapEntry<'a, B::ScalarMeta>>,
    ) -> Result<(), EE> {
        let mut stack = core::mem::take(&mut self.scratch_merge_stack);
        let mut local = core::mem::take(&mut self.scratch_merge_local);
        let mut slots = core::mem::take(&mut self.scratch_hash_slots);
        stack.clear();
        stack.push(MergeTask::Target(root_target, 0));
        let (max_merge_depth, saved_exp) =
            (self.limits.max_alias_depth.max(1), self.expanding.len());
        let tree = self.backend.tree();
        let res: Result<(), EE> = (|| {
            while let Some(task) = stack.pop() {
                match task {
                    MergeTask::PopAlias => {
                        self.expanding.pop();
                    }
                    MergeTask::Target(target, mdepth) => {
                        if mdepth >= max_merge_depth {
                            return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                        }
                        self.charge_expansion_node(0)?;
                        match B::node_kind(tree, target)? {
                            ProjKind::Alias => {
                                let (_, anchor) = self.lookup_anchor_at(target, None)?;
                                self.push_alias_target(anchor)?;
                                stack.push(MergeTask::PopAlias);
                                stack.push(MergeTask::Target(anchor, mdepth + 1));
                            }
                            ProjKind::Map => {
                                local.clear();
                                let nested_mark = stack.len();
                                for idx in 0..B::map_len(tree, target) {
                                    let Some(item) = B::map_entry_at(tree, target, idx)? else {
                                        continue;
                                    };
                                    self.charge_expansion_node(0)?;
                                    match item {
                                        RawMapEntry::Entry { entry, key, val } => {
                                            let (rk, prepared) =
                                                self.resolve_key_prepared(key, true, None)?;
                                            local.push(MapEntry {
                                                entry,
                                                val,
                                                rk: Some(rk),
                                                prepared: Some(prepared),
                                                keep: true,
                                            });
                                        }
                                        RawMapEntry::Merge { val, .. } => {
                                            if let Some(mv) = val {
                                                stack.push(MergeTask::Target(mv, mdepth + 1));
                                            }
                                        }
                                    }
                                }
                                stack[nested_mark..].reverse();
                                if let Err(dup_nid) = dedup_entries(
                                    &mut local,
                                    self.dup_policy,
                                    self.hash_seed,
                                    &mut slots,
                                ) {
                                    self.dup_entry = Some(dup_nid);
                                    return Err(EE::SyntaxError);
                                }
                                out.extend(local.drain(..).filter(|e| e.keep));
                            }
                            ProjKind::Seq => {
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
                                    stack.push(MergeTask::Target(elem, mdepth + 1));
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
        stack.push(EmitTask::Node(root, NR::Value, ProvCtx::Direct));
        while let Some(task) = stack.pop() {
            match task {
                EmitTask::PopAlias => {
                    self.expanding.pop();
                }
                EmitTask::PopMergeFrame => {
                    self.merge_frames.pop();
                }
                EmitTask::RegisterAnchors(nid) => self.register_subtree_anchors(nid),
                EmitTask::TokenComments(nid) => self.backend.on_token_comments(nid),
                EmitTask::CloseContainer(close_off, kind) => {
                    let close = self.sink.on_close(self.regs, close_off, kind);
                    self.check_act(close)?;
                    self.depth -= 1;
                }
                EmitTask::ExpandMerge(target_map, merge_entry, mv, ctx) => {
                    let mut merge_out = core::mem::take(&mut self.scratch_merge_out);
                    merge_out.clear();
                    let res = self.collect_merge_entries(mv, &mut merge_out);
                    if res.is_ok() {
                        if matches!(ctx, ProvCtx::Direct) {
                            self.register_subtree_anchors(B::merge_anchor_root(merge_entry, mv));
                        }
                        let (mark, seed) = (stack.len(), self.hash_seed);
                        let (direct_keys, merged_seen) =
                            self.merge_frames.last_mut().ok_or(EE::InvalidTarget)?;
                        for entry in merge_out.drain(..) {
                            let (Some(rk), Some(prepared)) = (entry.rk, entry.prepared) else {
                                continue;
                            };
                            if direct_keys.contains(&rk, seed) || !merged_seen.insert(rk, seed) {
                                continue;
                            }
                            let inh = match ctx {
                                ProvCtx::Direct => ProvCtx::Inherited(target_map, entry.entry),
                                other => other,
                            };
                            Self::push_prepared_entry(&mut stack, None, prepared, entry.val, inh);
                        }
                        stack[mark..].reverse();
                    }
                    merge_out.clear();
                    self.scratch_merge_out = merge_out;
                    res?;
                }
                EmitTask::PreparedKey(cn, key, ctx) => {
                    if B::HAS_FACTS
                        && let Some(nid) = cn
                    {
                        self.backend.on_token_comments(nid);
                    }
                    if !matches!(ctx, ProvCtx::Direct) {
                        self.charge_expansion_node(0)?;
                    }
                    self.emit_prepared_scalar(key, NR::Key, ctx)?;
                }
                EmitTask::Node(nid, role, ctx) => {
                    if !matches!(ctx, ProvCtx::Direct) {
                        self.charge_expansion_node(0)?;
                    }
                    match B::node_kind(tree, nid)? {
                        ProjKind::Scalar => {
                            let sc = self.prepare_scalar(nid)?;
                            self.emit_prepared_scalar(sc, role, ctx)?;
                        }
                        ProjKind::Alias => {
                            let (name, target) = self.lookup_anchor_at(nid, None)?;
                            let name_len = name.len();
                            self.push_alias_target(target)?;
                            self.backend.on_alias_visit(nid, name_len);
                            stack.push(EmitTask::PopAlias);
                            let next_ctx = match ctx {
                                ProvCtx::Direct => ProvCtx::Alias(nid, target),
                                other => other,
                            };
                            stack.push(EmitTask::Node(target, role, next_ctx));
                        }
                        ProjKind::Seq | ProjKind::Map if role == NR::Key => {
                            self.enter_depth()?;
                            let res = self.emit_complex_key(nid, ctx);
                            self.depth -= 1;
                            res?;
                        }
                        ProjKind::Seq => {
                            self.enter_depth()?;
                            self.resolve_tag(nid)?;
                            if matches!(ctx, ProvCtx::Direct) {
                                self.register_anchor_of(nid);
                            }
                            let (lo, close_off) = self.backend.on_container_header(nid, ctx)?;
                            self.emit_open(nid, lo, NK::Array, ctx)?;
                            stack.push(EmitTask::CloseContainer(close_off, NK::Array));
                            for i in (0..B::seq_len(tree, nid)).rev() {
                                if let Some((vn, item_nid)) = B::seq_item_at(tree, nid, i) {
                                    if let Some(v) = vn {
                                        stack.push(EmitTask::Node(v, NR::Value, ctx));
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
            ProvCtx::Inherited(map, src) => TapeProvenance::YamlInherited {
                target_map: NodeId(map),
                source_node: NodeId(src),
            },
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
    fn anchor_bytes(tree: Self::Tree, nid: u32) -> Option<&'a [u8]> {
        anchor_bytes(tree, NodeId(nid))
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

    fn scalar_raw_len(tree: Self::Tree, nid: u32) -> usize {
        scalar_payload_token(tree, NodeId(nid)).map_or(0, |(_, t)| tree.token_bytes(t).len())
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
    fn merge_anchor_root(merge_entry: u32, _: u32) -> u32 {
        merge_entry
    }
    #[inline]
    fn push_dropped_anchors(entry: u32, _: u32, stack: &mut Vec<EmitTask<'a, Self::ScalarMeta>>) {
        stack.push(EmitTask::RegisterAnchors(entry));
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
            Some(SK::YAML_MERGE_KEY) => Ok(Some(RawMapEntry::Merge {
                entry: en.0,
                val: entry_value_node(tree, en).map(|v| v.0),
            })),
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

    fn seq_item_at(tree: Self::Tree, nid: u32, idx: usize) -> Option<(Option<u32>, u32)> {
        let item = tree.children_of(NodeId(nid))[idx]
            .as_node()
            .filter(|&n| tree.is_kind(n, SK::ITEM))?;
        Some((entry_value_node(tree, item).map(|v| v.0), item.0))
    }

    fn visit_subtree_anchors(tree: Self::Tree, root: u32, mut f: impl FnMut(&'a [u8], u32)) {
        super::anchors::walk_preorder(tree, vec![NodeId(root)], |nid| {
            if let Some(name) = anchor_bytes(tree, nid) {
                f(name, nid.0);
            }
            true
        });
    }

    fn canonical_complex_key(
        tree: Self::Tree,
        nid: u32,
        max_bytes: Option<usize>,
    ) -> Result<Cow<'a, [u8]>, EE> {
        let n = NodeId(nid);
        if let Some(cap) = max_bytes {
            if let Some(r) = tree.clean_subtree_origin_range(n)
                && r.len() > cap
            {
                return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
            }
            let (mut total, mut stack) = (0usize, vec![ChildId::node(n)?]);
            while let Some(cid) = stack.pop() {
                if let Some(tid) = cid.as_token() {
                    total = total.saturating_add(super::token_total_bytes(tree, tid));
                    if total > cap {
                        return Err(EE::Limit(CstLimitError::NodeLimitExceeded));
                    }
                } else if let Some(cn) = cid.as_node() {
                    stack.extend(tree.children_of(cn).iter().rev().copied());
                }
            }
        }
        let mut out = Vec::new();
        tree.render_subtree_into(n, &mut out);
        Ok(Cow::Owned(
            core::str::from_utf8(&out)
                .map_err(|_| EE::SyntaxError)?
                .trim()
                .as_bytes()
                .to_vec(),
        ))
    }

    fn alias_direct_pos(&mut self, entry: u32, _: u32) -> u32 {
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
        tl.preorder.get(entry as usize).copied().unwrap_or(0)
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
    fn children_of(&self, node: &FastNode) -> &[u32] {
        let s = node.child_start as usize;
        &self.children[s..s + node.child_len as usize]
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
    on_doc: &'f mut dyn FnMut(&FastDoc<'a>) -> Result<bool, EE>,
}

struct TapePolicy<'a, 'f>(core::marker::PhantomData<(&'a [u8], &'f mut ())>);

impl<'a: 'f, 'f> YamlModePolicy for TapePolicy<'a, 'f> {
    const COLLECT_TRIVIA: bool = false;
    type Sink = FastDocSink<'a, 'f>;
    type NodeRef = u32;
    super::parse::impl_fast_props_policy!();

    #[inline(always)]
    fn src(s: &Self::Sink) -> &[u8] {
        s.doc.src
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
        record_fast_tag_directive(s.doc.src, start, end, &mut s.doc.tag_handles)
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
}

impl<'a, 'd> FastBackend<'a, 'd> {
    #[inline(always)]
    const fn new(doc: &'d FastDoc<'a>) -> Self {
        Self {
            doc,
            anchor_timeline: None,
        }
    }
}

impl<'a, 'd> YamlBackend<'a> for FastBackend<'a, 'd> {
    type Tree = &'d FastDoc<'a>;
    type ScalarMeta = ();

    #[inline(always)]
    fn tree(&self) -> Self::Tree {
        self.doc
    }
    #[inline(always)]
    fn hash_seed(&self) -> u64 {
        mix64(0x9E37_79B9_7F4A_7C15 ^ (self.doc.src.len() as u64))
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
    fn anchor_bytes(doc: Self::Tree, nid: u32) -> Option<&'a [u8]> {
        doc.anchor_bytes(&doc.nodes[nid as usize])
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
    fn scalar_raw_len(doc: Self::Tree, nid: u32) -> usize {
        let n = doc.nodes[nid as usize];
        if n.kind == FastKind::EmptyNull {
            0
        } else {
            (n.end - n.start) as usize
        }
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
            RawMapEntry::Merge {
                entry: raw_k & !MERGE_KEY_BIT,
                val: Some(val),
            }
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
    fn seq_item_at(doc: Self::Tree, nid: u32, idx: usize) -> Option<(Option<u32>, u32)> {
        let cs = doc.nodes[nid as usize].child_start as usize;
        Some((Some(doc.children[cs + idx]), 0))
    }
    fn visit_subtree_anchors(doc: Self::Tree, root: u32, mut f: impl FnMut(&'a [u8], u32)) {
        let mut stack = vec![root];
        while let Some(nid) = stack.pop() {
            let node = &doc.nodes[nid as usize];
            if let Some(name) = doc.anchor_bytes(node) {
                f(name, nid);
            }
            if matches!(node.kind, FastKind::Seq | FastKind::Map) {
                for &c in doc.children_of(node).iter().rev() {
                    stack.push(c & !MERGE_KEY_BIT);
                }
            }
        }
    }
    fn canonical_complex_key(
        doc: Self::Tree,
        nid: u32,
        max_bytes: Option<usize>,
    ) -> Result<Cow<'a, [u8]>, EE> {
        let n = doc.nodes[nid as usize];
        let slice = &doc.src[n.start as usize..n.end as usize];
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
    fn alias_direct_pos(&mut self, _: u32, kn: u32) -> u32 {
        let doc = self.doc;
        let _ = self.anchor_timeline.get_or_insert_with(|| {
            let mut by_name: BTreeMap<&'a [u8], Vec<(u32, u32)>> = BTreeMap::new();
            for (i, node) in doc.nodes.iter().enumerate() {
                if let Some(name) = doc.anchor_bytes(node) {
                    by_name.entry(name).or_default().push((i as u32, i as u32));
                }
            }
            AnchorTimeline {
                preorder: Vec::new(),
                by_name,
            }
        });
        kn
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
    max_depth: usize,
    mut on_doc: impl FnMut(&FastDoc<'a>, YamlProjectionLimits) -> Result<bool, YamlErrorInfo>,
) -> Result<(), YamlErrorInfo> {
    parse_fast_yaml_docs_dyn(src, max_depth, &mut on_doc)
}

#[inline(never)]
fn parse_fast_yaml_docs_dyn<'a>(
    src: &'a [u8],
    max_depth: usize,
    on_doc: &mut dyn FnMut(&FastDoc<'a>, YamlProjectionLimits) -> Result<bool, YamlErrorInfo>,
) -> Result<(), YamlErrorInfo> {
    check_yaml_input_bytes(src).map_err(|err| YamlErrorInfo::syntax(err, 0))?;
    let limits = YamlProjectionLimits {
        max_depth,
        ..YamlProjectionLimits::for_source_len(src.len())
    };
    let mut proj_err: Option<YamlErrorInfo> = None;
    let mut cb = |doc: &FastDoc<'a>| match on_doc(doc, limits) {
        Ok(cont) => Ok(cont),
        Err(info) => {
            proj_err = Some(info);
            Err(info.err)
        }
    };
    let sink = FastDocSink {
        doc: FastDoc::new(src),
        on_doc: &mut cb,
    };
    let parse_res = parse_yaml_with_policy_offset::<TapePolicy<'a, '_>>(sink, max_depth)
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
) -> Result<(S, FastBackend<'a, 'd>), YamlErrorInfo> {
    let mut proj = Projector::new(FastBackend::new(doc), sink, dup_policy, limits, schema);
    match proj.run_in_place() {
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

pub(super) fn validate_yaml_docs_fast_with_schema_offset(
    src: &[u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<(), YamlErrorInfo> {
    parse_fast_yaml_docs_offset(src, max_depth, |doc, limits| {
        let _ = run_fast_projector(doc, ValidateSink, dup_policy, limits, schema)?;
        Ok(true)
    })
}

pub(super) fn validate_yaml_refuse_dups_offset(
    src: &[u8],
    max_depth: usize,
    schema: YamlSchema,
) -> Result<(), YamlErrorInfo> {
    check_yaml_input_bytes(src).map_err(|err| YamlErrorInfo::syntax(err, 0))?;
    let sink = DirectTapeSink::new_validate(src, DuplicateKeyPolicy::Refuse, schema);
    match parse_yaml_with_policy_offset::<DirectTapePolicy<'_, '_>>(sink, max_depth) {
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
    validate_yaml_docs_fast_with_schema_offset(src, max_depth, DuplicateKeyPolicy::Refuse, schema)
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
        first_only: bool,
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
            hash_seed: mix64(0x9E37_79B9_7F4A_7C15 ^ (src.len() as u64)),
            root_end: src.len() as u64,
            frames: Vec::with_capacity(16),
            keys: Vec::with_capacity(32),
            hash_slots: Vec::new(),
            fallback: false,
            dup_hit: false,
        }
    }

    fn new_validate(src: &'a [u8], dup_policy: DuplicateKeyPolicy, schema: YamlSchema) -> Self {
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
            hash_seed: mix64(0x9E37_79B9_7F4A_7C15 ^ (src.len() as u64)),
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

    #[cold]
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

    #[cold]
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
    type Sink = DirectTapeSink<'a, 'f>;
    type NodeRef = ();
    super::parse::impl_fast_props_policy!();

    #[inline(always)]
    fn src(s: &Self::Sink) -> &[u8] {
        s.src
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
        _: &mut Self::Sink,
        _: usize,
        _: usize,
        _: &mut Vec<TriviaPiece>,
        _: &[TriviaPiece],
    ) -> Result<(), EE> {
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
/// without cloning `src` or constructing a [`CstTree`], enforcing the default maximum container
/// nesting depth (`128`) and [`DuplicateKeyPolicy::Last`].
pub fn parse_yaml_to_tape(src: &[u8]) -> Result<TreeTape<'_>, EE> {
    parse_yaml_to_tape_with_depth(src, DEFAULT_YAML_MAX_DEPTH, DuplicateKeyPolicy::Last)
}

/// Parses the first document of a YAML 1.2 input directly into a zero-copy [`TreeTape`]
/// without building a [`CstTree`], validating any trailing documents in the stream.
pub fn parse_yaml_to_tape_with_depth<'a>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
) -> Result<TreeTape<'a>, EE> {
    parse_yaml_to_tape_with_schema(src, max_depth, dup_policy, YamlSchema::Core)
}

/// Parses the first document of a YAML input directly into a zero-copy [`TreeTape`] under
/// `schema` without building a [`CstTree`], validating any trailing documents in the stream.
pub fn parse_yaml_to_tape_with_schema<'a>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<TreeTape<'a>, EE> {
    parse_yaml_to_tape_with_schema_offset(src, max_depth, dup_policy, schema).map_err(|e| e.err)
}

pub(crate) fn parse_yaml_to_tape_with_schema_offset<'a>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    schema: YamlSchema,
) -> Result<TreeTape<'a>, YamlErrorInfo> {
    check_yaml_input_bytes(src).map_err(|err| YamlErrorInfo::syntax(err, 0))?;
    let sink = DirectTapeSink::new(src, dup_policy, schema, true, None);
    match parse_yaml_with_policy_offset::<DirectTapePolicy<'a, '_>>(sink, max_depth) {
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
    parse_fast_yaml_docs_offset(src, max_depth, |doc, limits| {
        if first_tape.is_none() {
            let ts = TapeSink::with_capacity(doc.src, doc.nodes.len());
            let (ts, _) = run_fast_projector(doc, ts, dup_policy, limits, schema)?;
            let tape = ts.finish(doc.root_close()).map_err(|_| {
                YamlErrorInfo::syntax(EE::Limit(CstLimitError::NodeLimitExceeded), 0)
            })?;
            first_tape = Some(tape);
        } else {
            let _ = run_fast_projector(doc, ValidateSink, dup_policy, limits, schema)?;
        }
        Ok(true)
    })?;
    first_tape.ok_or_else(|| YamlErrorInfo::syntax(EE::InvalidTarget, 0))
}

/// Streams every document in a YAML 1.2 input directly into a reused zero-copy [`TreeTape`]
/// buffer without cloning `src` or building a [`CstTree`].
pub fn for_each_yaml_doc_tape<'a, E: From<EE>>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
    on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
    for_each_yaml_doc_tape_with_schema(src, max_depth, dup_policy, YamlSchema::Core, on_doc)
}

/// Streams every document in a YAML input under `schema` directly into a reused zero-copy
/// [`TreeTape`] buffer without cloning `src` or building a [`CstTree`].
pub fn for_each_yaml_doc_tape_with_schema<'a, E: From<EE>>(
    src: &'a [u8],
    max_depth: usize,
    dup_policy: DuplicateKeyPolicy,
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
    match for_each_yaml_doc_tape_with_schema_offset::<Wrap<E>>(
        src,
        max_depth,
        dup_policy,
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
    mut on_doc: impl FnMut(&TreeTape<'a>) -> Result<(), E>,
) -> Result<(), E> {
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
        let sink = DirectTapeSink::new(src, dup_policy, schema, false, Some(&mut cb));
        match parse_yaml_with_policy_offset::<DirectTapePolicy<'a, '_>>(sink, max_depth) {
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
    let parse_res = parse_fast_yaml_docs_offset(src, max_depth, |doc, limits| {
        let cur = doc_idx;
        doc_idx += 1;
        if cur < emitted_docs {
            let _ = run_fast_projector(doc, ValidateSink, dup_policy, limits, schema)?;
            return Ok(true);
        }
        let mut ts = reusable_sink.take().unwrap();
        ts.reset();
        let (mut ts, _) = run_fast_projector(doc, ts, dup_policy, limits, schema)?;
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
        assert!(validate_yaml_with_depth(deep, 2).is_err());
        assert!(parse_yaml_to_tape_with_depth(deep, 3, DuplicateKeyPolicy::Last).is_ok());
        assert!(parse_yaml_to_tape_with_depth(deep, 2, DuplicateKeyPolicy::Last).is_err());
    }
}
