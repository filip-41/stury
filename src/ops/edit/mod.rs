//! Unified format-aware byte-preserving document editing session ([`EditSession`]).

#![forbid(unsafe_code)]

#[cfg(feature = "fmt-json")]
pub(crate) mod fast_json;
/// Unified target resolution for paths, direct CST nodes, and tape provenance handles.
#[doc(hidden)]
pub mod path;
/// Post-commit round-trip, edit-application, and tape-equivalence verifier.
#[doc(hidden)]
pub mod verify;

use alloc::collections::BTreeSet;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use crate::model::TreeTape;
use crate::model::cst::driver::{CstEditDriver, DeleteOutcome, HoistedComment, MutationKind};
use crate::model::cst::editor::{BatchEditor, TapeProvenance, TextEdit, apply_edits};
use crate::model::cst::layout::ScalarEdit;
use crate::model::cst::source::{SourceBuf, SourceEncoding};
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId, TriviaPiece};
use crate::model::cst::trivia::CommentPolicy;
use crate::model::facts::{FactMask, TreeFacts};

pub use crate::model::cst::FormatId;
pub use crate::model::cst::driver::{
    FactEdit, FactSelector, InsertSpec, Position, UnshareEvent, ValueSpec,
};
pub use crate::model::cst::layout::EditError;
pub use path::{EditStep, EditTarget};

/// Resolves the active [`CstEditDriver`] for `format`.
pub(crate) fn driver_for_format(format: FormatId) -> Result<&'static dyn CstEditDriver, EditError> {
    crate::formats::dispatch::cst_driver(format).ok_or(EditError::InvalidTarget)
}

/// Serializes a projected `(TreeTape, Option<TreeFacts>)` into `target_format` bytes, returning
/// the encoded output and any dropped semantic facts.
fn write_tape_to_format(
    tape: &TreeTape<'_>,
    facts: Option<&TreeFacts>,
    target_format: FormatId,
) -> Result<(Vec<u8>, FactMask), EditError> {
    use crate::model::write::{WriteError, WriteOptions};
    let map_we = |e: WriteError| match e {
        WriteError::UnsupportedValue(_) => EditError::UnspellableValue,
        _ => EditError::InvalidTarget,
    };
    let wfmt = match target_format {
        FormatId::Jsonc | FormatId::Json5 => FormatId::Json,
        other => other,
    };
    let mut writer =
        crate::formats::make_tree_writer(wfmt, WriteOptions::default()).map_err(map_we)?;
    let mut out = Vec::new();
    let r1 = writer.write_tree(tape, facts, &mut out).map_err(map_we)?;
    let r2 = writer.finish(&mut out).map_err(map_we)?;
    Ok((out, r1.dropped_facts | r2.dropped_facts))
}

/// Converts a live CST into `target_format` bytes, returning dropped semantic facts.
fn convert_tree_to_format(
    tree: &CstTree,
    driver: &dyn CstEditDriver,
    target_format: FormatId,
) -> Result<(Vec<u8>, FactMask), EditError> {
    if tree.format().is_strict_subset_of(target_format) {
        return Ok((tree.render(), FactMask::NONE));
    }
    match (tree.format(), target_format) {
        #[cfg(feature = "fmt-json")]
        (FormatId::Jsonc | FormatId::Json5, FormatId::Json) => {
            return crate::formats::json::cst::convert_cst_to_strict_json(tree);
        }
        #[cfg(feature = "fmt-yaml")]
        (FormatId::Yaml, FormatId::Json | FormatId::Jsonc | FormatId::Json5) => {
            return crate::formats::yaml::cst::convert_yaml_to_json(tree);
        }
        #[cfg(feature = "fmt-xml")]
        (FormatId::Xml, FormatId::Json) => {
            return crate::formats::xml::cst::convert_xml_to_json(tree);
        }
        _ => {}
    }
    let (tape, facts, _) = driver.project_tape(tree)?;
    write_tape_to_format(&tape, facts.as_ref(), target_format)
}

/// Single path-addressed mutation inside an atomic [`EditSession::apply_batch`] call.
#[derive(Debug, Clone)]
pub enum BatchEditOp<'a> {
    /// Replaces the value at `path` with `value`.
    Set {
        /// Target path.
        path: &'a [EditStep<'a>],
        /// Replacement value.
        value: ValueSpec,
    },
    /// Replaces the value at `path` with a validated raw syntax fragment.
    ReplaceRaw {
        /// Target path.
        path: &'a [EditStep<'a>],
        /// Validated raw syntax bytes.
        raw: &'a str,
    },
    /// Inserts a member or item into `container` at `pos`.
    Insert {
        /// Container path.
        container: &'a [EditStep<'a>],
        /// Insertion position.
        pos: Position,
        /// Member or item to insert.
        spec: InsertSpec,
    },
    /// Deletes the member or item at `path`.
    Delete {
        /// Target path.
        path: &'a [EditStep<'a>],
    },
    /// Renames the member at `path` to `new_key`.
    Rename {
        /// Target path.
        path: &'a [EditStep<'a>],
        /// Replacement key name.
        new_key: &'a str,
    },
    /// Moves a member or item from `src` into `dst_container` at `pos`.
    Move {
        /// Source member or array item target.
        src: EditTarget<'a>,
        /// Destination container target.
        dst_container: EditTarget<'a>,
        /// Target insertion position inside `dst_container`.
        pos: Position,
    },
    /// Sets a comment or format metadata fact on `path`.
    SetFact {
        /// Target path.
        path: &'a [EditStep<'a>],
        /// Fact payload.
        fact: FactEdit,
    },
    /// Removes comments or format metadata from `path`.
    DeleteFact {
        /// Target path.
        path: &'a [EditStep<'a>],
        /// Fact zone selector.
        selector: FactSelector,
    },
}

/// Options controlling [`EditSession::commit`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct EditOptions {
    /// Permit layout reflow when formatting overrides are requested.
    pub reflow: bool,
    /// Allow unsharing YAML anchor/alias targets during edits.
    pub edit_anchors: bool,
    /// Controls whether detached comments (`>= 2` newlines) are preserved or deleted on removal.
    pub comment_policy: CommentPolicy,
    /// Optional space indentation width when `reflow` is enabled.
    pub indent: Option<usize>,
    /// Use tab indentation instead of spaces when `reflow` is enabled.
    pub tab: bool,
    /// Optional cross-spec output format (e.g. `Some(FormatId::Json)` to strip JSONC comments).
    pub target_format: Option<FormatId>,
    /// Run the post-commit CST verifier before returning.
    pub verify: bool,
}

/// Output of [`EditSession::commit`], pairing rendered UTF-8 bytes with minimal [`TextEdit`]s,
/// dropped facts, and original source encoding metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommitResult {
    /// Final normalized UTF-8 document bytes.
    pub bytes: Vec<u8>,
    /// Minimal sorted non-overlapping byte-range edits relative to epoch-0 UTF-8 source.
    pub edits: Vec<TextEdit>,
    /// Semantic fact kinds dropped due to cross-spec conversion.
    pub dropped: FactMask,
    /// Any YAML anchor/alias unsharing events triggered.
    pub unshared: Vec<UnshareEvent>,
    /// Original document encoding and BOM state.
    pub encoding: SourceEncoding,
}

#[cfg(feature = "__columnar")]
impl ValueSpec {
    /// Converts an owned [`crate::model::columnar::ScalarValue`] into a [`ValueSpec`]
    /// iteratively with a nesting depth bound matching `DEFAULT_MAX_DEPTH`.
    #[must_use]
    pub fn from_scalar(v: &crate::model::columnar::ScalarValue) -> Self {
        use crate::model::columnar::ScalarValue as SV;
        use alloc::boxed::Box;
        const MAX_DEPTH: usize = 1024;
        enum Frame<'a> {
            Arr(&'a [SV], Vec<ValueSpec>),
            Obj(&'a [(Box<str>, SV)], Vec<(String, ValueSpec)>),
        }
        fn leaf(v: &SV) -> Option<ValueSpec> {
            Some(match v {
                SV::Null | SV::Absent => ValueSpec::Null,
                SV::Bool(b) => ValueSpec::Bool(*b),
                SV::Int32(i) => ValueSpec::Int(i64::from(*i)),
                SV::Int64(i) => ValueSpec::Int(*i),
                SV::UInt64(u) => i64::try_from(*u)
                    .map(ValueSpec::Int)
                    .unwrap_or_else(|_| ValueSpec::Raw(alloc::format!("{u}"))),
                SV::Int128(i) => i64::try_from(*i)
                    .map(ValueSpec::Int)
                    .unwrap_or_else(|_| ValueSpec::Raw(alloc::format!("{i}"))),
                SV::Decimal128 { value, scale, .. } => {
                    let mut s = String::new();
                    crate::model::write::format_decimal128(*value, *scale, &mut s);
                    ValueSpec::Raw(s)
                }
                SV::Date32(d) => ValueSpec::Int(i64::from(*d)),
                SV::Timestamp64 { ticks, .. } => ValueSpec::Int(*ticks),
                SV::Float64(f) => ValueSpec::Float(*f),
                SV::Utf8(s) => ValueSpec::String(s.clone()),
                SV::Binary(b) | SV::Variant(b) => {
                    const HEX: &[u8; 16] = b"0123456789abcdef";
                    let mut s = String::with_capacity(2 + b.len() * 2);
                    s.push_str("0x");
                    for &byte in b {
                        s.push(HEX[(byte >> 4) as usize] as char);
                        s.push(HEX[(byte & 15) as usize] as char);
                    }
                    ValueSpec::String(s)
                }
                SV::List(_) | SV::Struct(_) => return None,
            })
        }
        let (mut stack, mut next, mut done) = (Vec::<Frame<'_>>::new(), Some(v), None);
        loop {
            if let Some(cur) = next.take() {
                if let Some(l) = leaf(cur) {
                    done = Some(l);
                } else {
                    match cur {
                        SV::List(xs) if xs.is_empty() => done = Some(ValueSpec::Array(Vec::new())),
                        SV::List(xs) => stack.push(Frame::Arr(xs, Vec::with_capacity(xs.len()))),
                        SV::Struct(fs) if fs.is_empty() => {
                            done = Some(ValueSpec::Object(Vec::new()))
                        }
                        SV::Struct(fs) => stack.push(Frame::Obj(fs, Vec::with_capacity(fs.len()))),
                        _ => unreachable!(),
                    }
                }
                continue;
            }
            let child_depth = stack.len();
            match stack.last_mut() {
                None => return done.unwrap_or(ValueSpec::Null),
                Some(Frame::Arr(src, dst)) => {
                    if let Some(val) = done.take() {
                        dst.push(val);
                    }
                    while dst.len() < src.len() {
                        if child_depth >= MAX_DEPTH {
                            dst.push(ValueSpec::Null);
                            continue;
                        }
                        let cur = &src[dst.len()];
                        if let Some(l) = leaf(cur) {
                            dst.push(l);
                        } else {
                            next = Some(cur);
                            break;
                        }
                    }
                    if next.is_none()
                        && let Some(Frame::Arr(_, dst)) = stack.pop()
                    {
                        done = Some(ValueSpec::Array(dst));
                    }
                }
                Some(Frame::Obj(src, dst)) => {
                    if let Some(val) = done.take() {
                        dst.push((String::from(src[dst.len()].0.as_ref()), val));
                    }
                    while dst.len() < src.len() {
                        let (k, cur) = &src[dst.len()];
                        if child_depth >= MAX_DEPTH {
                            dst.push((String::from(k.as_ref()), ValueSpec::Null));
                            continue;
                        }
                        if let Some(l) = leaf(cur) {
                            dst.push((String::from(k.as_ref()), l));
                        } else {
                            next = Some(cur);
                            break;
                        }
                    }
                    if next.is_none()
                        && let Some(Frame::Obj(_, dst)) = stack.pop()
                    {
                        done = Some(ValueSpec::Object(dst));
                    }
                }
            }
        }
    }
}

impl CommitResult {
    /// Re-encodes [`Self::bytes`] into [`Self::encoding`] (restoring UTF-16LE/BE and/or BOM).
    #[must_use]
    pub fn render_original_encoding(&self) -> Vec<u8> {
        if matches!(self.encoding, SourceEncoding::Utf8 { has_bom: false }) {
            return self.bytes.clone();
        }
        SourceBuf::encode_from_utf8(&self.bytes, self.encoding)
            .unwrap_or_else(|_| self.bytes.clone())
    }
}

#[cfg(feature = "fmt-html")]
#[derive(Debug, Clone)]
struct HtmlSessionState {
    editor: crate::formats::html::edit::HtmlEditor,
    encoding: SourceEncoding,
    cst_index: alloc::sync::Arc<[(u32, NodeId)]>,
}

#[cfg(feature = "fmt-markdown")]
#[derive(Debug, Clone)]
struct InnerFmState {
    session: alloc::boxed::Box<EditSession>,
    info: crate::formats::markdown::cst::FrontmatterInfo,
    /// Leading comment-only bytes preserved verbatim when seeding a comment-only YAML block.
    preserved_prefix: Vec<u8>,
    dirty: bool,
}

/// Stateful, format-aware, byte-preserving document editor built directly over [`CstTree`]
/// (and byte-span [`crate::formats::html::edit::HtmlEditor`] for [`FormatId::Html`]).
#[derive(Debug, Clone)]
pub struct EditSession {
    format: FormatId,
    driver: Option<&'static dyn CstEditDriver>,
    tree: CstTree,
    #[cfg(feature = "fmt-html")]
    html: Option<HtmlSessionState>,
    #[cfg(feature = "fmt-markdown")]
    inner_fm: Option<InnerFmState>,
    comment_policy: CommentPolicy,
    edit_anchors: bool,
    pending_unshared: Vec<UnshareEvent>,
    hoisted_detached: Vec<HoistedComment>,
}

macro_rules! delegate_edit_ops {
    ($(
        $(#[$meta:meta])*
        pub fn $name:ident(&mut self, $target:ident: EditTarget<'_> $(, $arg:ident: $ty:ty)*) -> Result<$ret:ty, EditError>
            => $kind:expr;
    )*) => {
        $(
            $(#[$meta])*
            pub fn $name(&mut self, $target: EditTarget<'_> $(, $arg: $ty)*) -> Result<$ret, EditError> {
                self.mutate_target($target, $kind, |d, t, c| d.$name(t, c $(, $arg)*))
            }
        )*
    };
}

impl EditSession {
    /// Parses UTF-8 bytes without BOM into an [`EditSession`].
    pub fn parse(src: &[u8], format: FormatId) -> Result<Self, EditError> {
        Self::from_source_buf(SourceBuf::from_utf8(src.to_vec())?, format)
    }

    /// Attempts a zero-CST surgical byte-span patch on strict RFC 8259 JSON `raw` bytes for pure
    /// scalar `Set` and/or key `Rename` operations, returning `Ok(Some(commit))` when applicable
    /// or `Ok(None)` when the caller should fall back to [`EditSession::parse_encoded`].
    #[cfg(feature = "fmt-json")]
    #[doc(hidden)]
    pub fn try_fast_json_commit(
        raw: &[u8],
        ops: &[BatchEditOp<'_>],
        opts: EditOptions,
    ) -> Result<Option<CommitResult>, EditError> {
        fast_json::try_fast_json_commit(raw, ops, opts)
    }

    /// Attempts a zero-CST surgical byte-span patch on HCL2 `raw` bytes for static scalar `Set`
    /// operations on top-level or nested attribute/block/object/tuple paths, returning
    /// `Ok(Some(commit))` when applicable or `Ok(None)` when the caller should fall back to
    /// [`EditSession::parse_encoded`].
    #[cfg(feature = "fmt-config")]
    #[doc(hidden)]
    pub fn try_fast_hcl_commit(
        raw: &[u8],
        ops: &[BatchEditOp<'_>],
        opts: EditOptions,
    ) -> Result<Option<CommitResult>, EditError> {
        if ops.is_empty()
            || opts.verify
            || (opts.reflow && (opts.indent.is_some() || opts.tab))
            || opts.target_format.is_some_and(|tf| tf != FormatId::Hcl)
        {
            return Ok(None);
        }
        let Some(sets) = ops
            .iter()
            .map(|op| match op {
                BatchEditOp::Set { path, value } if !path.is_empty() => Some((*path, value)),
                _ => None,
            })
            .collect::<Option<Vec<_>>>()
        else {
            return Ok(None);
        };
        let Some(res) = crate::formats::hcl::fast_edit(raw, &sets)? else {
            return Ok(None);
        };
        Ok(Some(CommitResult {
            bytes: res.bytes,
            edits: res.edits,
            dropped: FactMask::NONE,
            unshared: Vec::new(),
            encoding: res.encoding,
        }))
    }

    /// Attempts a lossless, zero-CST byte-span edit on HTML5 `raw` bytes for a batch of
    /// [`BatchEditOp`] mutations, preserving 100% of untouched bytes verbatim.
    #[cfg(feature = "fmt-html")]
    #[doc(hidden)]
    pub fn try_fast_html_commit(
        raw: &[u8],
        ops: &[BatchEditOp<'_>],
        opts: EditOptions,
    ) -> Result<Option<CommitResult>, EditError> {
        if ops.is_empty() {
            return Ok(None);
        }
        let enc = SourceBuf::detect_encoding(raw);
        let buf = SourceBuf::from_encoded(raw, enc)?;
        let mut session = Self::from_html_source_buf(buf, false)?;
        session.apply_batch(ops)?;
        session.commit(opts).map(Some)
    }

    /// Decodes `raw` bytes using `encoding` (or auto-detected BOM encoding when `None`).
    pub fn parse_encoded(
        raw: &[u8],
        encoding: Option<SourceEncoding>,
        format: FormatId,
    ) -> Result<Self, EditError> {
        let enc = encoding.unwrap_or_else(|| SourceBuf::detect_encoding(raw));
        Self::from_source_buf(SourceBuf::from_encoded(raw, enc)?, format)
    }

    #[cfg(feature = "fmt-html")]
    fn from_html_source_buf(buf: SourceBuf, build_cst: bool) -> Result<Self, EditError> {
        let encoding = buf.encoding();
        let editor = crate::formats::html::edit::HtmlEditor::from_utf8_vec(buf.as_bytes().to_vec())
            .map_err(map_html_edit_err)?;
        let tree = if build_cst {
            crate::formats::html::cst::build_html_cst_from_editor(&editor, buf)?
        } else {
            let mut b = crate::model::cst::tree::CstBuilder::new(
                FormatId::Html,
                SourceBuf::from_utf8(Vec::new())?,
            );
            let _ = b.start_node(crate::model::cst::SyntaxKind::ROOT, 0, 0)?;
            let _ = b.finish_node()?;
            b.finish()?
        };
        let cst_index: alloc::sync::Arc<[(u32, NodeId)]> = if build_cst {
            let mut pairs: Vec<(u32, NodeId)> = tree
                .nodes()
                .iter()
                .enumerate()
                .filter_map(|(idx, n)| {
                    (n.syntax_kind() == crate::model::cst::SyntaxKind::XML_ELEMENT)
                        .then_some((n.meta, NodeId(idx as u32)))
                })
                .collect();
            pairs.sort_unstable_by_key(|&(meta, nid)| (meta, nid.0));
            pairs.dedup_by_key(|(meta, _)| *meta);
            alloc::sync::Arc::from(pairs)
        } else {
            alloc::sync::Arc::from(Vec::new())
        };
        Ok(Self {
            format: FormatId::Html,
            driver: Some(crate::formats::html::cst::html_driver()),
            tree,
            html: Some(HtmlSessionState {
                editor,
                encoding,
                cst_index,
            }),
            #[cfg(feature = "fmt-markdown")]
            inner_fm: None,
            comment_policy: CommentPolicy::PreserveDetached,
            edit_anchors: false,
            pending_unshared: Vec::new(),
            hoisted_detached: Vec::new(),
        })
    }

    fn from_source_buf(buf: SourceBuf, format: FormatId) -> Result<Self, EditError> {
        #[cfg(feature = "fmt-html")]
        if format == FormatId::Html {
            return Self::from_html_source_buf(buf, true);
        }
        let driver = driver_for_format(format)?;
        Ok(Self {
            format,
            driver: Some(driver),
            tree: driver.parse(buf)?,
            #[cfg(feature = "fmt-html")]
            html: None,
            #[cfg(feature = "fmt-markdown")]
            inner_fm: None,
            comment_policy: CommentPolicy::PreserveDetached,
            edit_anchors: false,
            pending_unshared: Vec::new(),
            hoisted_detached: Vec::new(),
        })
    }

    /// Shared reference to the live [`CstTree`].
    #[inline]
    #[must_use]
    pub fn tree(&self) -> &CstTree {
        &self.tree
    }
    /// Returns the session's [`FormatId`].
    #[inline]
    #[must_use]
    pub const fn format(&self) -> FormatId {
        self.format
    }
    /// Sets the default [`CommentPolicy`] used by [`Self::delete`] and [`Self::move_node`].
    #[inline]
    pub fn set_comment_policy(&mut self, policy: CommentPolicy) {
        self.comment_policy = policy;
    }
    /// Enables or disables automatic YAML alias/anchor unsharing during mutating edits.
    #[inline]
    pub fn set_edit_anchors(&mut self, allow: bool) {
        self.edit_anchors = allow;
    }
    /// Returns whether YAML alias/anchor unsharing is enabled on this session.
    #[inline]
    pub(crate) const fn edit_anchors(&self) -> bool {
        self.edit_anchors
    }

    /// Resolves `target` to a live CST [`ChildId`].
    pub fn resolve(&mut self, target: EditTarget<'_>) -> Result<ChildId, EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref hs) = self.html {
            return html_resolve_child_id(&hs.editor, &self.tree, &hs.cst_index, target);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_resolve_path(self, steps);
        }
        let driver = self.driver.ok_or(EditError::InvalidTarget)?;
        path::resolve_target_with_driver(&mut self.tree, driver, target, path::ResolveMode::Read)
    }

    /// Resolves `target` for a mutating edit, unsharing YAML aliases/merge keys when
    /// `edit_anchors` is enabled (or returning [`EditError::AliasUnshare`] otherwise).
    pub(crate) fn resolve_for_edit(
        &mut self,
        target: EditTarget<'_>,
    ) -> Result<ChildId, EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref hs) = self.html {
            return html_resolve_child_id(&hs.editor, &self.tree, &hs.cst_index, target);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_resolve_path(self, steps);
        }
        self.with_unshare_rollback(|s| {
            let driver = s.driver.ok_or(EditError::InvalidTarget)?;
            path::resolve_target_with_driver(
                &mut s.tree,
                driver,
                target,
                path::ResolveMode::Mutate {
                    allow_unshare: s.edit_anchors,
                    unshared: &mut s.pending_unshared,
                },
            )
        })
    }

    #[cfg(feature = "fmt-markdown")]
    fn project_dirty_markdown_tape(
        &self,
        fm: &InnerFmState,
    ) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        let mut tmp = self.tree.clone();
        let mut fm_clone = fm.session.clone();
        let committed = fm_clone.commit(EditOptions {
            comment_policy: self.comment_policy,
            edit_anchors: self.edit_anchors,
            ..Default::default()
        })?;
        let mut merged = fm.preserved_prefix.clone();
        merged.extend_from_slice(&committed.bytes);
        crate::formats::markdown::cst::set_frontmatter_body(&mut tmp, fm.info, merged)?;
        let (tape, facts) = crate::formats::markdown::cst::project_markdown_tape_owned(&tmp)?;
        let prov = crate::formats::markdown::cst::build_markdown_tape_provenance(&tape, &self.tree);
        Ok((tape, facts, prov))
    }

    /// Projects a [`TreeTape`], optional [`TreeFacts`], and [`TapeProvenance`] map from the live CST.
    pub fn project_tape(
        &self,
    ) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref hs) = self.html {
            let (tape, facts) = crate::formats::html::parse_html(hs.editor.source())
                .map_err(|_| EditError::SyntaxError)?;
            let prov = crate::formats::html::cst::build_html_tape_provenance(&tape, &self.tree);
            return Ok((tape, facts, prov));
        }
        #[cfg(feature = "fmt-markdown")]
        if let Some(ref fm) = self.inner_fm
            && fm.dirty
        {
            return self.project_dirty_markdown_tape(fm);
        }
        let driver = self.driver.ok_or(EditError::InvalidTarget)?;
        driver.project_tape(&self.tree)
    }

    /// Projects a [`TreeTape`], optional [`TreeFacts`], and [`TapeProvenance`] map from the live
    /// CST while retaining all duplicate keys (for formats that otherwise deduplicate on projection).
    pub fn project_tape_all_keys(
        &self,
    ) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref hs) = self.html {
            let (tape, facts) = crate::formats::html::parse_html(hs.editor.source())
                .map_err(|_| EditError::SyntaxError)?;
            let prov = crate::formats::html::cst::build_html_tape_provenance(&tape, &self.tree);
            return Ok((tape, facts, prov));
        }
        #[cfg(feature = "fmt-markdown")]
        if let Some(ref fm) = self.inner_fm
            && fm.dirty
        {
            return self.project_dirty_markdown_tape(fm);
        }
        let driver = self.driver.ok_or(EditError::InvalidTarget)?;
        driver.project_tape_all_keys(&self.tree)
    }

    /// Resolves a [`TapeProvenance`] handle to a live CST [`ChildId`] for read-only inspection.
    pub fn resolve_provenance(&self, entry: TapeProvenance) -> Result<ChildId, EditError> {
        path::resolve_provenance_read(&self.tree, entry)
    }

    /// Resolves a [`TapeProvenance`] handle to a live mutable CST [`ChildId`], unsharing YAML aliases when allowed.
    pub fn resolve_provenance_for_edit(
        &mut self,
        entry: TapeProvenance,
    ) -> Result<ChildId, EditError> {
        let driver = self.driver.ok_or(EditError::InvalidTarget)?;
        driver.resolve_provenance_mut(
            &mut self.tree,
            entry,
            self.edit_anchors,
            &mut self.pending_unshared,
        )
    }

    fn resolve_and_prepare(
        &mut self,
        target: EditTarget<'_>,
        kind: MutationKind,
    ) -> Result<ChildId, EditError> {
        let driver = self.driver.ok_or(EditError::InvalidTarget)?;
        let cid = path::resolve_target_with_driver(
            &mut self.tree,
            driver,
            target,
            path::ResolveMode::Mutate {
                allow_unshare: self.edit_anchors,
                unshared: &mut self.pending_unshared,
            },
        )?;
        driver.prepare_mutation(
            &mut self.tree,
            cid,
            kind,
            self.edit_anchors,
            &mut self.pending_unshared,
        )
    }

    fn with_unshare_rollback<R>(
        &mut self,
        f: impl FnOnce(&mut Self) -> Result<R, EditError>,
    ) -> Result<R, EditError> {
        let saved = self
            .edit_anchors
            .then(|| (self.tree.clone(), self.pending_unshared.len()));
        let res = f(self);
        if res.is_err()
            && let Some((tree, len)) = saved
        {
            self.tree = tree;
            self.pending_unshared.truncate(len);
        }
        res
    }

    fn mutate_target<R>(
        &mut self,
        target: EditTarget<'_>,
        kind: MutationKind,
        op: impl FnOnce(&dyn CstEditDriver, &mut CstTree, ChildId) -> Result<R, EditError>,
    ) -> Result<R, EditError> {
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown && self.inner_fm.is_some() {
            md_flush_inner_fm(self, self.comment_policy, self.edit_anchors)?;
        }
        self.with_unshare_rollback(|s| {
            let driver = s.driver.ok_or(EditError::InvalidTarget)?;
            let cid = s.resolve_and_prepare(target, kind)?;
            op(driver, &mut s.tree, cid)
        })
    }

    /// Runs a group of session mutations atomically, rolling back on any error.
    pub fn transaction<E>(&mut self, f: impl FnOnce(&mut Self) -> Result<(), E>) -> Result<(), E> {
        let saved = (
            self.tree.clone(),
            self.pending_unshared.len(),
            self.hoisted_detached.clone(),
        );
        #[cfg(feature = "fmt-html")]
        let saved_html = self.html.clone();
        #[cfg(feature = "fmt-markdown")]
        let saved_inner_fm = self.inner_fm.clone();
        let res = f(self);
        if res.is_err() {
            (self.tree, self.hoisted_detached) = (saved.0, saved.2);
            self.pending_unshared.truncate(saved.1);
            #[cfg(feature = "fmt-html")]
            {
                self.html = saved_html;
            }
            #[cfg(feature = "fmt-markdown")]
            {
                self.inner_fm = saved_inner_fm;
            }
        }
        res
    }

    /// Replaces the value at `target` with `value`, preserving surrounding whitespace and comments.
    pub fn set(&mut self, target: EditTarget<'_>, value: ValueSpec) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_set_target(&mut hs.editor, &self.tree, &hs.cst_index, target, value);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_set_path(self, steps, value);
        }
        self.mutate_target(target, MutationKind::ValueReplace, |d, t, c| {
            d.set(t, c, value)
        })
    }

    /// Inserts a new member or item into `container` at `pos`, inheriting style and spacing.
    pub fn insert(
        &mut self,
        container: EditTarget<'_>,
        pos: Position,
        spec: InsertSpec,
    ) -> Result<NodeId, EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_insert_target(
                &mut hs.editor,
                &self.tree,
                &hs.cst_index,
                container,
                pos,
                spec,
            );
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = container
        {
            return md_insert_path(self, steps, pos, spec);
        }
        self.mutate_target(container, MutationKind::ContainerMutate, |d, t, c| {
            d.insert(t, c, pos, spec)
        })
    }

    /// Renames an object member key in place, inheriting its quote / unquoted identifier style.
    pub fn rename(&mut self, target: EditTarget<'_>, new_key: &str) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_rename_target(&mut hs.editor, &self.tree, target, new_key);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_rename_path(self, steps, new_key);
        }
        self.mutate_target(target, MutationKind::RenameKey, |d, t, c| {
            d.rename(t, c, new_key)
        })
    }

    /// Replaces the value at `target` with a validated raw syntax fragment.
    pub fn replace_raw(&mut self, target: EditTarget<'_>, raw: &str) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_replace_raw_target(&mut hs.editor, &self.tree, target, raw);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_replace_raw_path(self, steps, raw);
        }
        self.mutate_target(target, MutationKind::ValueReplace, |d, t, c| {
            d.replace_raw(t, c, raw)
        })
    }

    /// Sets a comment or format metadata fact on `target`.
    pub fn set_fact(&mut self, target: EditTarget<'_>, fact: FactEdit) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_set_fact_target(&mut hs.editor, &self.tree, target, fact);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_set_fact_path(self, steps, fact);
        }
        let kind = MutationKind::FactMutate {
            is_yaml_anchor: matches!(fact, FactEdit::YamlAnchor(_)),
        };
        self.mutate_target(target, kind, |d, t, c| d.set_fact(t, c, fact))
    }

    /// Removes comments or format metadata from the selected fact zone on `target`.
    pub fn delete_fact(
        &mut self,
        target: EditTarget<'_>,
        selector: FactSelector,
    ) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_delete_fact_target(&mut hs.editor, &self.tree, target, selector);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_delete_fact_path(self, steps, selector);
        }
        let kind = MutationKind::FactMutate {
            is_yaml_anchor: matches!(selector, FactSelector::YamlAnchor),
        };
        self.mutate_target(target, kind, |d, t, c| d.delete_fact(t, c, selector))
    }

    /// Reorders direct members/items of `container` according to the permutation `new_order`.
    pub fn reorder(
        &mut self,
        container: EditTarget<'_>,
        new_order: &[usize],
    ) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_reorder_target(&mut hs.editor, &self.tree, container, new_order);
        }
        self.mutate_target(container, MutationKind::ContainerMutate, |d, t, c| {
            d.reorder(t, c, new_order)
        })
    }

    delegate_edit_ops! {
        /// Formats a flow container subtree into pretty-printed multiline block layout.
        pub fn flow_to_block(&mut self, target: EditTarget<'_>, indent: usize, tab: bool) -> Result<(), EditError>
            => MutationKind::LayoutConvert;
        /// Collapses a multiline container subtree into compact single-line flow layout.
        pub fn block_to_flow(&mut self, target: EditTarget<'_>) -> Result<(), EditError>
            => MutationKind::LayoutConvert;
    }

    /// Applies a [`ScalarEdit`] (`Logical` or `RawToken`) to the scalar at `target`.
    pub fn set_scalar(
        &mut self,
        target: EditTarget<'_>,
        edit: ScalarEdit<'_>,
    ) -> Result<(), EditError> {
        match edit {
            ScalarEdit::Logical(s) => self.set(target, ValueSpec::String(String::from(s))),
            ScalarEdit::RawToken(raw) => self.replace_raw(target, raw),
        }
    }

    /// Deletes the member or array item at `target` using the session's [`CommentPolicy`].
    pub fn delete(&mut self, target: EditTarget<'_>) -> Result<(), EditError> {
        self.delete_inner(target, self.comment_policy, true)
    }

    /// Deletes the member or array item at `target` using an explicit [`CommentPolicy`].
    pub fn delete_with_policy(
        &mut self,
        target: EditTarget<'_>,
        policy: CommentPolicy,
    ) -> Result<(), EditError> {
        self.delete_inner(target, policy, false)
    }

    fn delete_inner(
        &mut self,
        target: EditTarget<'_>,
        policy: CommentPolicy,
        record: bool,
    ) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = self.html {
            return html_delete_target(&mut hs.editor, &self.tree, target);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = target
        {
            return md_delete_path(self, steps, policy);
        }
        let outcome = self.mutate_target(target, MutationKind::DeleteEntry, |d, t, c| {
            d.delete(t, c, policy)
        })?;
        self.record_delete_outcome(outcome, policy, record);
        Ok(())
    }

    fn record_delete_outcome(
        &mut self,
        outcome: DeleteOutcome,
        policy: CommentPolicy,
        record: bool,
    ) {
        if let Some(ft) = outcome.deleted_first_token {
            if policy == CommentPolicy::DeleteAttached || record || outcome.hoisted.is_none() {
                self.hoisted_detached.retain(|h| h.token != ft);
            } else if let Some(ref new_h) = outcome.hoisted {
                for h in self.hoisted_detached.iter_mut().filter(|h| h.token == ft) {
                    (h.owner, h.token) = (new_h.owner, new_h.token);
                }
            }
        }
        if record
            && policy == CommentPolicy::PreserveDetached
            && let Some(h) = outcome.hoisted
        {
            self.hoisted_detached.push(h);
        }
    }

    /// Moves a member or item from `src` into `dst_container` at `pos`.
    pub fn move_node(
        &mut self,
        src: EditTarget<'_>,
        dst_container: EditTarget<'_>,
        pos: Position,
    ) -> Result<(), EditError> {
        #[cfg(feature = "fmt-html")]
        if self.html.is_some() {
            return Err(EditError::LayoutConflict);
        }
        #[cfg(feature = "fmt-markdown")]
        if self.format == FormatId::Markdown && self.inner_fm.is_some() {
            md_flush_inner_fm(self, self.comment_policy, self.edit_anchors)?;
        }
        let pol = self.comment_policy;
        let outcome = self.with_unshare_rollback(|s| {
            let driver = s.driver.ok_or(EditError::LayoutConflict)?;
            let sc = s.resolve_and_prepare(src, MutationKind::DeleteEntry)?;
            let dc = s.resolve_and_prepare(dst_container, MutationKind::ContainerMutate)?;
            driver.move_node(&mut s.tree, sc, dc, pos, pol)
        })?;
        self.record_delete_outcome(outcome, pol, true);
        Ok(())
    }

    /// Sets the value at `path`, inserting missing leaf object keys (and creating missing
    /// intermediate `{}` objects when `autovivify` is `true`).
    pub fn set_path(
        &mut self,
        path: &[EditStep<'_>],
        value: ValueSpec,
        autovivify: bool,
    ) -> Result<(), EditError> {
        if path.is_empty() {
            return Err(EditError::InvalidTarget);
        }
        if self.resolve(EditTarget::Path(path)).is_ok() {
            return self.set(EditTarget::Path(path), value);
        }
        let (leaf_key_owned, parent): (String, &[EditStep<'_>]) = match path.split_last() {
            Some((EditStep::Key(leaf_key), parent)) => (String::from(*leaf_key), parent),
            Some((EditStep::Attr(attr), parent)) => (alloc::format!("@{attr}"), parent),
            _ => return Err(EditError::NotFound),
        };
        if autovivify && !parent.is_empty() {
            return self.transaction(|s| {
                for depth in 1..=parent.len() {
                    let prefix = &parent[..depth];
                    if s.resolve(EditTarget::Path(prefix)).is_err() {
                        let Some((EditStep::Key(k), par)) = prefix.split_last() else {
                            return Err(EditError::NotFound);
                        };
                        let _ = s.insert(
                            EditTarget::Path(par),
                            Position::Last,
                            InsertSpec::Member {
                                key: String::from(*k),
                                value: ValueSpec::Object(Vec::new()),
                            },
                        )?;
                    }
                }
                let _ = s.insert(
                    EditTarget::Path(parent),
                    Position::Last,
                    InsertSpec::Member {
                        key: leaf_key_owned,
                        value,
                    },
                )?;
                Ok(())
            });
        }
        let _ = self.insert(
            EditTarget::Path(parent),
            Position::Last,
            InsertSpec::Member {
                key: leaf_key_owned,
                value,
            },
        )?;
        Ok(())
    }

    /// Applies a batch of path mutations atomically in one coalesced pass.
    ///
    /// Consecutive same-depth leaf value updates (`Set` / `ReplaceRaw`) are pre-resolved while
    /// container hash indices stay warm and coalesced per target; consecutive indexed `Delete`
    /// siblings are sorted descending so earlier removals never shift later indices. Any error
    /// rolls back the session completely.
    pub fn apply_batch(&mut self, ops: &[BatchEditOp<'_>]) -> Result<(), EditError> {
        if ops.is_empty() {
            return Ok(());
        }
        self.transaction(|s| s.apply_batch_inner(ops))
    }

    fn apply_batch_inner(&mut self, ops: &[BatchEditOp<'_>]) -> Result<(), EditError> {
        let mut i = 0usize;
        while i < ops.len() {
            #[cfg(feature = "fmt-html")]
            let has_html = self.html.is_some();
            #[cfg(not(feature = "fmt-html"))]
            let has_html = false;
            let skip_coalesce = has_html || self.format == FormatId::Markdown;
            if !skip_coalesce
                && let Some(driver) = self.driver
                && let Some(p0) = batch_value_path(&ops[i])
            {
                let mut end = i + 1;
                while end < ops.len()
                    && batch_value_path(&ops[end]).is_some_and(|p| p.len() == p0.len())
                {
                    end += 1;
                }
                if end - i > 1 {
                    let unshared_before = self.pending_unshared.len();
                    let mut resolved: Vec<(ChildId, usize)> = Vec::with_capacity(end - i);
                    let mut seen: BTreeSet<ChildId> = BTreeSet::new();
                    for (off, op) in ops[i..end].iter().enumerate() {
                        let cid = self.resolve_and_prepare(
                            EditTarget::Path(batch_value_path(op).unwrap()),
                            MutationKind::ValueReplace,
                        )?;
                        if self.pending_unshared.len() != unshared_before {
                            resolved.push((cid, i + off));
                            end = i + off + 1;
                            break;
                        }
                        if !seen.insert(cid) {
                            end = i + off;
                            break;
                        }
                        resolved.push((cid, i + off));
                    }
                    for (cid, k) in resolved {
                        match &ops[k] {
                            BatchEditOp::Set { value, .. } => {
                                driver.set(&mut self.tree, cid, value.clone())?;
                            }
                            BatchEditOp::ReplaceRaw { raw, .. } => {
                                driver.replace_raw(&mut self.tree, cid, raw)?;
                            }
                            _ => unreachable!(),
                        }
                    }
                    i = end;
                    continue;
                }
            }
            if let BatchEditOp::Delete { path } = ops[i]
                && let Some((EditStep::Index(_), parent)) = path.split_last()
            {
                let mut end = i + 1;
                while end < ops.len()
                    && matches!(ops[end], BatchEditOp::Delete { path: p } if matches!(p.split_last(), Some((EditStep::Index(_), par)) if par == parent))
                {
                    end += 1;
                }
                if end - i > 1 {
                    let mut order: Vec<(usize, usize)> = (i..end)
                        .map(|k| match ops[k] {
                            BatchEditOp::Delete { path: p } => match p.last() {
                                Some(EditStep::Index(idx)) => (*idx, k),
                                _ => unreachable!(),
                            },
                            _ => unreachable!(),
                        })
                        .collect();
                    order.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
                    order.dedup_by_key(|(idx, _)| *idx);
                    for (_, k) in order {
                        if let BatchEditOp::Delete { path: p } = ops[k] {
                            self.delete(EditTarget::Path(p))?;
                        }
                    }
                    i = end;
                    continue;
                }
            }
            match &ops[i] {
                BatchEditOp::ReplaceRaw { path, raw } => {
                    self.replace_raw(EditTarget::Path(path), raw)?;
                }
                BatchEditOp::Set { path, value } => {
                    self.set(EditTarget::Path(path), value.clone())?;
                }
                BatchEditOp::Insert {
                    container,
                    pos,
                    spec,
                } => {
                    self.insert(EditTarget::Path(container), *pos, spec.clone())?;
                }
                BatchEditOp::Delete { path } => {
                    self.delete(EditTarget::Path(path))?;
                }
                BatchEditOp::Rename { path, new_key } => {
                    self.rename(EditTarget::Path(path), new_key)?;
                }
                BatchEditOp::Move {
                    src,
                    dst_container,
                    pos,
                } => {
                    self.move_node(*src, *dst_container, *pos)?;
                }
                BatchEditOp::SetFact { path, fact } => {
                    self.set_fact(EditTarget::Path(path), fact.clone())?;
                }
                BatchEditOp::DeleteFact { path, selector } => {
                    self.delete_fact(EditTarget::Path(path), selector.clone())?;
                }
            }
            i += 1;
        }
        Ok(())
    }

    /// Finalizes the editing session, returning UTF-8 bytes, minimal [`TextEdit`]s, and metadata.
    pub fn commit(&mut self, opts: EditOptions) -> Result<CommitResult, EditError> {
        #[cfg(feature = "fmt-html")]
        if let Some(ref hs) = self.html {
            return html_commit_session(hs, opts);
        }
        let driver = self.driver.ok_or(EditError::InvalidTarget)?;
        if !opts.edit_anchors && !self.pending_unshared.is_empty() {
            return Err(EditError::AliasUnshare);
        }
        #[cfg(feature = "fmt-markdown")]
        let has_dirty_fm = self.inner_fm.as_ref().is_some_and(|fm| fm.dirty);
        #[cfg(not(feature = "fmt-markdown"))]
        let has_dirty_fm = false;
        let will_mutate = has_dirty_fm
            || (opts.comment_policy == CommentPolicy::DeleteAttached
                && !self.hoisted_detached.is_empty())
            || (opts.reflow && (opts.indent.is_some() || opts.tab));
        let saved_tree = will_mutate.then(|| self.tree.clone());
        #[cfg(feature = "fmt-markdown")]
        let saved_inner_fm = has_dirty_fm.then(|| self.inner_fm.clone());
        let saved_unshared_len = self.pending_unshared.len();
        #[cfg(feature = "fmt-markdown")]
        let res = if has_dirty_fm {
            md_flush_inner_fm(self, opts.comment_policy, opts.edit_anchors)
                .and_then(|()| self.commit_cst_inner(driver, opts))
        } else {
            self.commit_cst_inner(driver, opts)
        };
        #[cfg(not(feature = "fmt-markdown"))]
        let res = self.commit_cst_inner(driver, opts);
        if res.is_err() {
            if let Some(tree) = saved_tree {
                self.tree = tree;
            }
            #[cfg(feature = "fmt-markdown")]
            if let Some(fm) = saved_inner_fm {
                self.inner_fm = fm;
            }
            self.pending_unshared.truncate(saved_unshared_len);
        }
        res
    }

    fn commit_cst_inner(
        &mut self,
        driver: &'static dyn CstEditDriver,
        opts: EditOptions,
    ) -> Result<CommitResult, EditError> {
        if opts.comment_policy == CommentPolicy::DeleteAttached && !self.hoisted_detached.is_empty()
        {
            strip_hoisted_comments(&mut self.tree, &self.hoisted_detached)?;
        }
        if opts.reflow && (opts.indent.is_some() || opts.tab) {
            driver.reflow_root(&mut self.tree, opts.indent.unwrap_or(2), opts.tab)?;
        }
        let target_fmt = opts.target_format.unwrap_or(self.format);
        let (cross_spec, encoding) = (target_fmt != self.format, self.tree.source().encoding());
        let (bytes, edits, dropped) = if cross_spec {
            let (bytes, dropped) = convert_tree_to_format(&self.tree, driver, target_fmt)?;
            let edits = if bytes == self.tree.source().as_bytes() {
                Vec::new()
            } else {
                vec![TextEdit {
                    start: 0,
                    end: self.tree.source().len(),
                    replacement: bytes.clone(),
                }]
            };
            (bytes, edits, dropped)
        } else if self.tree.is_clean() {
            (
                self.tree.source().as_bytes().to_vec(),
                Vec::new(),
                FactMask::NONE,
            )
        } else {
            let edits = self.tree.render_edits();
            (
                apply_edits(self.tree.source().as_bytes(), &edits),
                edits,
                FactMask::NONE,
            )
        };
        let result = CommitResult {
            bytes,
            edits,
            dropped,
            unshared: self.pending_unshared.clone(),
            encoding,
        };
        if opts.verify {
            if !cross_spec || crate::formats::dispatch::cst_driver(target_fmt).is_some() {
                verify::verify_commit(&self.tree, target_fmt, &result, cross_spec)?;
            } else {
                crate::formats::dispatch::validate_bytes(
                    &result.bytes,
                    target_fmt,
                    &crate::formats::dispatch::ReadOptions::default(),
                    &crate::host::InlineExecutor,
                    &crate::host::NeverCancel,
                )
                .map_err(|_| EditError::InvalidResult)?;
            }
        }
        self.hoisted_detached.clear();
        self.pending_unshared.clear();
        Ok(result)
    }
}

/// Resolves `path` to a [`TreeTape`] node index (`require_unique_key` rejects duplicate keys).
#[cfg_attr(not(feature = "query-core"), allow(dead_code))]
pub(crate) fn resolve_tape_path(
    tape: &TreeTape<'_>,
    path: &[EditStep<'_>],
    require_unique_key: bool,
) -> Option<usize> {
    let nodes = tape.nodes();
    let (mut cur, mut buf) = ((!nodes.is_empty()).then_some(0usize)?, Vec::new());
    for step in path {
        let node = *nodes.get(cur)?;
        let (end, mut p, mut found) = (
            cur.saturating_add(node.n() as usize).min(nodes.len()),
            cur + 1,
            None,
        );
        match (node.kind()?, step) {
            (crate::model::NodeKind::Object, EditStep::Key(want)) => {
                let mut count = 0usize;
                while p < end {
                    let vi = tape.next_sibling(p);
                    if vi >= end {
                        break;
                    }
                    if nodes[p].kind() == Some(crate::model::NodeKind::String)
                        && tape.decode_string_lossy(nodes[p], &mut buf) == *want
                    {
                        (found, count) = (Some(vi), count + 1);
                    }
                    p = tape.next_sibling(vi);
                }
                if require_unique_key && count != 1 {
                    return None;
                }
            }
            (crate::model::NodeKind::Array, EditStep::Index(idx)) => {
                let mut i = 0;
                while p < end {
                    if i == *idx {
                        found = Some(p);
                        break;
                    }
                    (i, p) = (i + 1, tape.next_sibling(p));
                }
            }
            _ => return None,
        }
        cur = found?;
    }
    Some(cur)
}

fn batch_value_path<'a>(op: &BatchEditOp<'a>) -> Option<&'a [EditStep<'a>]> {
    match op {
        BatchEditOp::Set { path, .. } | BatchEditOp::ReplaceRaw { path, .. } => Some(path),
        _ => None,
    }
}

/// Strips exact hoisted [`TriviaPiece`] subsequences from live anchor tokens without double-slicing.
fn strip_hoisted_comments(tree: &mut CstTree, hoisted: &[HoistedComment]) -> Result<(), EditError> {
    let mut updates: Vec<(NodeId, TokenId, Vec<TriviaPiece>, bool)> = Vec::new();
    for h in hoisted {
        let Ok(tok_cid) = ChildId::token(h.token) else {
            continue;
        };
        if h.pieces.is_empty()
            || !tree.is_node_reachable_from_root(h.owner)
            || !tree.children_of(h.owner).contains(&tok_cid)
        {
            continue;
        }
        let slot = updates
            .iter()
            .position(|(_, t, _, _)| *t == h.token)
            .unwrap_or_else(|| {
                updates.push((
                    h.owner,
                    h.token,
                    tree.leading_trivia(h.token).to_vec(),
                    false,
                ));
                updates.len() - 1
            });
        let lead = &mut updates[slot].2;
        if let Some(pos) = lead.windows(h.pieces.len()).position(|w| w == h.pieces) {
            lead.drain(pos..pos + h.pieces.len());
            updates[slot].3 = true;
        }
    }
    let (mut ed, mut any) = (BatchEditor::new(tree), false);
    for (owner, token, lead, changed) in updates {
        if changed {
            ed.set_lead(owner, token, lead);
            any = true;
        }
    }
    if any {
        ed.commit()?;
    }
    Ok(())
}

#[cfg(all(test, feature = "fmt-json"))]
mod tests {
    use super::*;

    #[test]
    fn edit_session_basic_roundtrip_and_strict_conversion() {
        let raw = b"{\n  \"a\": 1, // keep\n  \"b\": 'hi'\n}\n";
        let mut s = EditSession::parse(raw, FormatId::Json5).expect("parse");
        s.set(EditTarget::Path(&[EditStep::Key("a")]), ValueSpec::Int(42))
            .expect("set");
        s.insert(
            EditTarget::Path(&[]),
            Position::Last,
            InsertSpec::Member {
                key: String::from("c"),
                value: ValueSpec::Array(vec![ValueSpec::Bool(true), ValueSpec::Null]),
            },
        )
        .expect("insert");
        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("commit");
        assert!(res.bytes.windows(16).any(|w| w == b"\"a\": 42, // keep"));
        let strict = s
            .commit(EditOptions {
                target_format: Some(FormatId::Json),
                verify: true,
                ..Default::default()
            })
            .expect("strict");
        assert!(strict.dropped.contains(FactMask::COMMENT | FactMask::STYLE));
    }

    #[test]
    fn apply_batch_validates_overwritten_ops_and_deduplicates_index_deletes() {
        let raw = b"{\"a\": 1, \"arr\": [10, 20, 30, 40]}";
        let mut s = EditSession::parse(raw, FormatId::Json).expect("parse");

        // Invalid overwritten ReplaceRaw must fail and roll back cleanly.
        assert!(
            s.apply_batch(&[
                BatchEditOp::ReplaceRaw {
                    path: &[EditStep::Key("a")],
                    raw: "{broken",
                },
                BatchEditOp::Set {
                    path: &[EditStep::Key("a")],
                    value: ValueSpec::Int(2),
                },
            ])
            .is_err()
        );
        // Non-finite float overwritten by a valid Set must still fail and roll back.
        assert!(
            s.apply_batch(&[
                BatchEditOp::Set {
                    path: &[EditStep::Key("a")],
                    value: ValueSpec::Float(f64::NAN),
                },
                BatchEditOp::Set {
                    path: &[EditStep::Key("a")],
                    value: ValueSpec::Int(3),
                },
            ])
            .is_err()
        );
        assert_eq!(
            s.commit(EditOptions::default()).unwrap().bytes,
            raw.as_slice()
        );

        // Duplicate indexed deletes targeting the same element remove it once.
        s.apply_batch(&[
            BatchEditOp::Delete {
                path: &[EditStep::Key("arr"), EditStep::Index(1)],
            },
            BatchEditOp::Delete {
                path: &[EditStep::Key("arr"), EditStep::Index(1)],
            },
        ])
        .expect("dedup delete");
        let out = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("commit");
        assert_eq!(out.bytes, b"{\"a\": 1, \"arr\": [10, 30, 40]}");
    }

    #[test]
    fn set_path_autovivify_rolls_back_on_nan_value() {
        let raw = br#"{"existing": 1}"#;
        let mut s = EditSession::parse(raw, FormatId::Json).expect("parse");
        assert!(
            s.set_path(
                &[EditStep::Key("new"), EditStep::Key("nested")],
                ValueSpec::Float(f64::NAN),
                true,
            )
            .is_err()
        );
        assert_eq!(
            s.commit(EditOptions::default()).unwrap().bytes,
            raw.as_slice()
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn yaml_edit_anchors_single_op_rollback_and_complex_key_verify() {
        let yaml = b"base: &a\n  x: 1\nref: *a\n";
        let mut s = EditSession::parse(yaml, FormatId::Yaml).expect("parse yaml");
        s.set_edit_anchors(true);
        assert!(
            crate::ops::diff::apply_patch_to_session(
                &mut s,
                &[crate::ops::diff::DiffOp::Replace {
                    path: String::from("/ref/x"),
                    old_value: None,
                    value: crate::ops::diff::DiffValue::Bytes(vec![1, 2]),
                }],
            )
            .is_err()
        );
        let out = s.commit(EditOptions::default()).expect("commit").bytes;
        assert_eq!(out, yaml.as_slice());

        // YAML complex container key passes post-commit verifier without false positive.
        let complex = b"? [a, b]\n: val\nother: 1\n";
        let mut sc = EditSession::parse(complex, FormatId::Yaml).expect("parse complex yaml");
        sc.set(
            EditTarget::Path(&[EditStep::Key("other")]),
            ValueSpec::Int(2),
        )
        .expect("set other");
        let res = sc
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("verify complex key yaml");
        assert!(
            core::str::from_utf8(&res.bytes)
                .unwrap()
                .contains("other: 2")
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn failed_commit_preserves_pending_unshared_and_hoisted_detached() {
        let yaml = b"base: &a\n  x: 1\n# detached\n\ndrop_me: 0\n# detached\nref: *a\n";
        let mut s = EditSession::parse(yaml, FormatId::Yaml).expect("parse yaml");
        s.set_edit_anchors(true);
        s.delete(EditTarget::Path(&[EditStep::Key("drop_me")]))
            .expect("delete drop_me");
        s.set(
            EditTarget::Path(&[EditStep::Key("ref"), EditStep::Key("x")]),
            ValueSpec::Int(2),
        )
        .expect("unshare ref/x");
        assert!(!s.pending_unshared.is_empty());
        assert!(!s.hoisted_detached.is_empty());

        // A failing mid-commit with `DeleteAttached` (unsupported tree-writer target) must roll
        // back `self.tree` and leave both `pending_unshared` and `hoisted_detached` intact.
        assert!(
            s.commit(EditOptions {
                edit_anchors: true,
                comment_policy: CommentPolicy::DeleteAttached,
                target_format: Some(FormatId::Csv),
                ..Default::default()
            })
            .is_err()
        );
        assert!(!s.pending_unshared.is_empty());
        assert!(!s.hoisted_detached.is_empty());

        // Retrying with `CommentPolicy::PreserveDetached` after the failed `DeleteAttached`
        // commit keeps both `# detached` comments (hoisted + surviving entry's own comment).
        let mut s_preserve = s.clone();
        let preserved = s_preserve
            .commit(EditOptions {
                edit_anchors: true,
                comment_policy: CommentPolicy::PreserveDetached,
                verify: true,
                ..Default::default()
            })
            .expect("preserve retry after failed DeleteAttached commit");
        assert!(!preserved.unshared.is_empty());
        let preserved_out = core::str::from_utf8(&preserved.bytes).unwrap();
        assert_eq!(
            preserved_out.matches("# detached").count(),
            2,
            "{preserved_out}"
        );
        assert!(preserved_out.contains("x: 2"), "{preserved_out}");

        // Retrying with `edit_anchors: false` must still fail with `AliasUnshare`
        // without stripping or clearing `hoisted_detached`.
        assert_eq!(
            s.commit(EditOptions {
                edit_anchors: false,
                comment_policy: CommentPolicy::DeleteAttached,
                ..Default::default()
            }),
            Err(EditError::AliasUnshare)
        );
        assert!(!s.pending_unshared.is_empty());
        assert!(!s.hoisted_detached.is_empty());

        // Retrying with `edit_anchors: true` and `DeleteAttached` strips ONLY the hoisted
        // `# detached` comment, preserves the surviving entry's untouched `# detached` comment,
        // reports the preserved unshare event, and clears both buffers.
        let res = s
            .commit(EditOptions {
                edit_anchors: true,
                comment_policy: CommentPolicy::DeleteAttached,
                verify: true,
                ..Default::default()
            })
            .expect("commit after retries");
        assert!(!res.unshared.is_empty());
        let out = core::str::from_utf8(&res.bytes).unwrap();
        assert_eq!(out.matches("# detached").count(), 1, "{out}");
        assert!(out.contains("# detached\nref:"), "{out}");
        assert!(out.contains("x: 2"), "{out}");
        assert!(s.pending_unshared.is_empty());
        assert!(s.hoisted_detached.is_empty());

        // A failing mid-commit with `reflow: true` also restores `self.tree`.
        let flow = b"{a: 1, b: 2}\n";
        let mut s_reflow = EditSession::parse(flow, FormatId::Yaml).expect("parse flow yaml");
        assert!(
            s_reflow
                .commit(EditOptions {
                    reflow: true,
                    indent: Some(4),
                    target_format: Some(FormatId::Csv),
                    ..Default::default()
                })
                .is_err()
        );
        assert_eq!(
            s_reflow.commit(EditOptions::default()).unwrap().bytes,
            flow.as_slice()
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn resolve_tape_path_ignores_non_string_yaml_scalar_keys() {
        let yaml = b"null: 1\ntrue: 3\n\"\": 2\n";
        let s = EditSession::parse(yaml, FormatId::Yaml).expect("parse yaml");
        let (tape, _, _) = s.project_tape().expect("project yaml tape");
        assert_eq!(tape.nodes()[1].kind(), Some(crate::model::NodeKind::Null));
        let idx = resolve_tape_path(&tape, &[EditStep::Key("")], true)
            .expect("empty string key must resolve uniquely despite non-string scalar keys");
        assert_eq!(
            tape.nodes()[idx].kind(),
            Some(crate::model::NodeKind::Number)
        );
        assert_eq!(tape.raw_bytes(tape.nodes()[idx]), Some(b"2".as_slice()));
    }
}

#[cfg(feature = "fmt-html")]
mod html_bridge {
    use alloc::format;
    use alloc::string::String;
    use alloc::vec;
    use alloc::vec::Vec;

    use crate::formats::html::DEFAULT_HTML_MAX_DEPTH;
    use crate::formats::html::edit::{HtmlChildSpec, HtmlEditor, HtmlInsertPos, HtmlNodeId};
    use crate::model::cst::CstLimitError;
    use crate::model::cst::FormatId;
    use crate::model::cst::SyntaxKind as SK;
    use crate::model::cst::driver::{
        EditStep, FactEdit, FactSelector, InsertSpec, Position, ValueSpec,
    };
    use crate::model::cst::editor::TextEdit;
    use crate::model::cst::layout::EditError;
    use crate::model::cst::tree::{ChildId, CstTree, NodeId};
    use crate::model::facts::FactMask;

    use super::{CommitResult, EditOptions, EditTarget, HtmlSessionState};

    fn is_html_doc_section(tag: &str) -> bool {
        tag.eq_ignore_ascii_case("body")
            || tag.eq_ignore_ascii_case("head")
            || tag.eq_ignore_ascii_case("frameset")
    }

    fn is_html_table_section(tag: &str) -> bool {
        tag.eq_ignore_ascii_case("tbody")
            || tag.eq_ignore_ascii_case("thead")
            || tag.eq_ignore_ascii_case("tfoot")
    }

    fn is_html_table_cell(tag: &str) -> bool {
        tag.eq_ignore_ascii_case("td") || tag.eq_ignore_ascii_case("th")
    }

    fn implicit_table_wrappers(parent_tag: &str, child_tag: &str) -> usize {
        if parent_tag.eq_ignore_ascii_case("table") {
            if is_html_table_cell(child_tag) {
                2
            } else if child_tag.eq_ignore_ascii_case("tr") {
                1
            } else {
                0
            }
        } else if is_html_table_section(parent_tag) && is_html_table_cell(child_tag) {
            1
        } else {
            0
        }
    }

    fn html_node_depth(editor: &HtmlEditor, mut id: HtmlNodeId, next_child_tag: &str) -> usize {
        let mut depth = 0usize;
        let mut table_implicit = 0usize;
        let mut prev_tag = next_child_tag;
        let mut top = None;
        let mut second = None;
        while !id.is_document() {
            depth += 1;
            if let Some(cur_tag) = editor.tag_name(id) {
                table_implicit += implicit_table_wrappers(cur_tag, prev_tag);
                prev_tag = cur_tag;
            } else {
                prev_tag = "";
            }
            second = top;
            top = Some(id);
            let Some(p) = editor.parent(id) else {
                break;
            };
            id = p;
        }
        let doc_implicit = match top {
            None => {
                if next_child_tag.eq_ignore_ascii_case("html") {
                    0
                } else if is_html_doc_section(next_child_tag) {
                    1
                } else {
                    2
                }
            }
            Some(root_elem)
                if editor
                    .tag_name(root_elem)
                    .is_some_and(|t| t.eq_ignore_ascii_case("html")) =>
            {
                match second {
                    Some(child) if editor.tag_name(child).is_some_and(is_html_doc_section) => 0,
                    Some(_) => 1,
                    None => usize::from(!is_html_doc_section(next_child_tag)),
                }
            }
            Some(root_elem) if editor.tag_name(root_elem).is_some_and(is_html_doc_section) => 1,
            Some(_) => 2,
        };
        depth + table_implicit + doc_implicit
    }

    fn with_html_rollback<R>(
        editor: &mut HtmlEditor,
        f: impl FnOnce(&mut HtmlEditor) -> Result<R, EditError>,
    ) -> Result<R, EditError> {
        let saved = editor.clone();
        let res = f(editor);
        if res.is_err() {
            *editor = saved;
        }
        res
    }

    #[derive(Debug, Clone)]
    pub(super) enum HtmlTarget {
        Element(HtmlNodeId),
        Attr { elem: HtmlNodeId, name: String },
        Text(HtmlNodeId),
    }

    pub(super) use crate::formats::html::cst::map_html_edit_err;

    fn value_spec_to_attr_string(value: &ValueSpec) -> Result<String, EditError> {
        match value {
            ValueSpec::String(s) => Ok(s.clone()),
            ValueSpec::Int(n) => Ok(format!("{n}")),
            ValueSpec::Bool(b) => Ok(String::from(if *b { "true" } else { "false" })),
            ValueSpec::Float(f) if f.is_finite() => Ok(format!("{f}")),
            ValueSpec::Raw(raw)
                if crate::model::diag::canonical_decimal(raw.as_bytes()).is_some() =>
            {
                Ok(raw.clone())
            }
            _ => Err(EditError::UnspellableValue),
        }
    }

    fn value_spec_to_text_string(value: &ValueSpec) -> Option<String> {
        match value {
            ValueSpec::Null => Some(String::new()),
            ValueSpec::String(s) => Some(s.clone()),
            ValueSpec::Int(n) => Some(format!("{n}")),
            ValueSpec::Bool(b) => Some(String::from(if *b { "true" } else { "false" })),
            ValueSpec::Float(f) if f.is_finite() => Some(format!("{f}")),
            ValueSpec::Raw(raw)
                if crate::model::diag::canonical_decimal(raw.as_bytes()).is_some() =>
            {
                Some(raw.clone())
            }
            _ => None,
        }
    }

    pub(super) const SYNTH_HTML_TAG: u32 = 1 << 30;

    pub(super) fn decode_html_id(tree: &CstTree, nid: NodeId) -> Result<HtmlNodeId, EditError> {
        if (nid.0 & SYNTH_HTML_TAG) != 0 {
            return Ok(HtmlNodeId(nid.0 & !SYNTH_HTML_TAG));
        }
        let meta = tree.node(nid).ok_or(EditError::NotFound)?.meta;
        Ok(HtmlNodeId(meta))
    }

    pub(super) fn encode_html_id(
        tree: &CstTree,
        cst_index: &[(u32, NodeId)],
        id: HtmlNodeId,
    ) -> Result<NodeId, EditError> {
        if id.is_document() {
            return Ok(tree
                .children_of(tree.root())
                .iter()
                .find_map(|c| {
                    c.as_node()
                        .filter(|&n| tree.kind_of(n) == Some(SK::XML_DOCUMENT))
                })
                .unwrap_or_else(|| tree.root()));
        }
        if let Ok(pos) = cst_index.binary_search_by_key(&id.0, |&(meta, _)| meta) {
            return Ok(cst_index[pos].1);
        }
        if id.0 >= SYNTH_HTML_TAG {
            return Err(EditError::Limit(CstLimitError::NodeLimitExceeded));
        }
        Ok(NodeId(id.0 | SYNTH_HTML_TAG))
    }

    fn resolve_target(
        editor: &HtmlEditor,
        tree: &CstTree,
        target: EditTarget<'_>,
    ) -> Result<HtmlTarget, EditError> {
        match target {
            EditTarget::Node(cid) => {
                let nid = cid.as_node().ok_or(EditError::InvalidTarget)?;
                let id = decode_html_id(tree, nid)?;
                if id.is_document() || editor.tag_name(id).is_some() {
                    Ok(HtmlTarget::Element(id))
                } else {
                    Err(EditError::NotFound)
                }
            }
            EditTarget::Path(steps) => {
                let mut cur = HtmlNodeId::DOCUMENT;
                for (idx, &step) in steps.iter().enumerate() {
                    let is_last = idx + 1 == steps.len();
                    match step {
                        EditStep::Attr(name) => {
                            if !is_last || cur.is_document() {
                                return Err(EditError::InvalidTarget);
                            }
                            return Ok(HtmlTarget::Attr {
                                elem: cur,
                                name: String::from(name),
                            });
                        }
                        EditStep::Key(k) if k.starts_with('@') => {
                            if !is_last || cur.is_document() {
                                return Err(EditError::InvalidTarget);
                            }
                            return Ok(HtmlTarget::Attr {
                                elem: cur,
                                name: String::from(&k[1..]),
                            });
                        }
                        EditStep::Key("#text") => {
                            if !is_last || cur.is_document() {
                                return Err(EditError::InvalidTarget);
                            }
                            return Ok(HtmlTarget::Text(cur));
                        }
                        EditStep::Key(tag) | EditStep::ExpandedName { local: tag, .. } => {
                            cur = editor
                                .find_child_by_tag(cur, tag)
                                .ok_or(EditError::NotFound)?;
                        }
                        EditStep::Index(i) => {
                            if cur.is_document() {
                                cur = editor
                                    .children(cur)
                                    .get(i)
                                    .copied()
                                    .ok_or(EditError::NotFound)?;
                            } else {
                                let sibs = editor.same_name_siblings(cur);
                                if sibs.len() >= 2 && sibs[0] == cur {
                                    cur = sibs.get(i).copied().ok_or(EditError::NotFound)?;
                                } else {
                                    cur = editor
                                        .children(cur)
                                        .get(i)
                                        .copied()
                                        .ok_or(EditError::NotFound)?;
                                }
                            }
                        }
                    }
                }
                Ok(HtmlTarget::Element(cur))
            }
        }
    }

    pub(super) fn html_resolve_child_id(
        editor: &HtmlEditor,
        tree: &CstTree,
        cst_index: &[(u32, NodeId)],
        target: EditTarget<'_>,
    ) -> Result<ChildId, EditError> {
        match resolve_target(editor, tree, target)? {
            HtmlTarget::Element(id) | HtmlTarget::Text(id) => {
                Ok(ChildId::node(encode_html_id(tree, cst_index, id)?)?)
            }
            HtmlTarget::Attr { elem, name } => {
                if editor.has_attribute(elem, &name) {
                    Ok(ChildId::node(encode_html_id(tree, cst_index, elem)?)?)
                } else {
                    Err(EditError::NotFound)
                }
            }
        }
    }

    fn apply_object_members(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        cst_index: &[(u32, NodeId)],
        elem: HtmlNodeId,
        members: &[(String, ValueSpec)],
    ) -> Result<(), EditError> {
        with_html_rollback(editor, |ed| {
            let mut attrs = Vec::new();
            let mut child_members = Vec::new();
            for (k, v) in members {
                if let Some(attr) = k.strip_prefix('@') {
                    attrs.push((attr, value_spec_to_attr_string(v)?));
                } else {
                    child_members.push((k.as_str(), v));
                }
            }
            for (k, v) in attrs {
                ed.set_attribute(elem, k, &v).map_err(map_html_edit_err)?;
            }
            if !child_members.is_empty() || members.is_empty() {
                ed.set_text(elem, "").map_err(map_html_edit_err)?;
                for (k, v) in child_members {
                    insert_member_into(
                        ed,
                        tree,
                        cst_index,
                        elem,
                        HtmlInsertPos::Last,
                        k,
                        v.clone(),
                    )?;
                }
            }
            Ok(())
        })
    }

    fn insert_member_into(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        cst_index: &[(u32, NodeId)],
        parent: HtmlNodeId,
        pos: HtmlInsertPos,
        key: &str,
        value: ValueSpec,
    ) -> Result<NodeId, EditError> {
        struct InsertTask {
            parent: HtmlNodeId,
            pos: HtmlInsertPos,
            key: String,
            value: ValueSpec,
            elem_depth: usize,
            array_depth: usize,
            record_result: bool,
        }

        let base_depth = if key.starts_with('@') || key == "#text" {
            0
        } else {
            html_node_depth(editor, parent, key)
        };
        let mut stack = vec![InsertTask {
            parent,
            pos,
            key: String::from(key),
            value,
            elem_depth: base_depth,
            array_depth: 0,
            record_result: true,
        }];
        let mut result_id = NodeId::NONE;

        while let Some(task) = stack.pop() {
            if let Some(attr) = task.key.strip_prefix('@') {
                let val = value_spec_to_attr_string(&task.value)?;
                editor
                    .set_attribute(task.parent, attr, &val)
                    .map_err(map_html_edit_err)?;
                if task.record_result {
                    result_id = encode_html_id(tree, cst_index, task.parent)?;
                }
                continue;
            }
            if task.key == "#text" {
                let Some(txt) = value_spec_to_text_string(&task.value) else {
                    return Err(EditError::UnspellableValue);
                };
                let id = editor
                    .insert_child(task.parent, task.pos, HtmlChildSpec::Text(txt))
                    .map_err(map_html_edit_err)?;
                if task.record_result {
                    result_id = encode_html_id(tree, cst_index, id)?;
                }
                continue;
            }
            if let ValueSpec::Array(items) = task.value {
                if items.is_empty() {
                    return Err(EditError::EmptyMarkupArray);
                }
                if task.elem_depth >= DEFAULT_HTML_MAX_DEPTH {
                    return Err(EditError::Limit(CstLimitError::DepthExceeded));
                }
                if task.array_depth >= DEFAULT_HTML_MAX_DEPTH {
                    return Err(EditError::Limit(CstLimitError::DepthExceeded));
                }
                let next_arr = task.array_depth + 1;
                let len = items.len();
                match task.pos {
                    HtmlInsertPos::First | HtmlInsertPos::After(_) | HtmlInsertPos::At(_) => {
                        for (idx, item) in items.into_iter().enumerate() {
                            stack.push(InsertTask {
                                parent: task.parent,
                                pos: task.pos,
                                key: task.key.clone(),
                                value: item,
                                elem_depth: task.elem_depth,
                                array_depth: next_arr,
                                record_result: task.record_result && idx + 1 == len,
                            });
                        }
                    }
                    HtmlInsertPos::Last | HtmlInsertPos::Before(_) => {
                        for (rev_idx, item) in items.into_iter().rev().enumerate() {
                            stack.push(InsertTask {
                                parent: task.parent,
                                pos: task.pos,
                                key: task.key.clone(),
                                value: item,
                                elem_depth: task.elem_depth,
                                array_depth: next_arr,
                                record_result: task.record_result && rev_idx == 0,
                            });
                        }
                    }
                }
                continue;
            }
            if task.elem_depth >= DEFAULT_HTML_MAX_DEPTH {
                return Err(EditError::Limit(CstLimitError::DepthExceeded));
            }
            if let Some(txt) = value_spec_to_text_string(&task.value) {
                let id = editor
                    .insert_child(
                        task.parent,
                        task.pos,
                        HtmlChildSpec::Element {
                            tag: task.key,
                            attrs: Vec::new(),
                            text: (!txt.is_empty()).then_some(txt),
                        },
                    )
                    .map_err(map_html_edit_err)?;
                if task.record_result {
                    result_id = encode_html_id(tree, cst_index, id)?;
                }
                continue;
            }
            match task.value {
                ValueSpec::Object(members) => {
                    let inserted_is_root_html =
                        task.parent.is_document() && task.key.eq_ignore_ascii_case("html");
                    let parent_table_tag = if task.key.eq_ignore_ascii_case("table") {
                        Some("table")
                    } else if is_html_table_section(&task.key) {
                        Some("tbody")
                    } else {
                        None
                    };
                    let id = editor
                        .insert_child(
                            task.parent,
                            task.pos,
                            HtmlChildSpec::Element {
                                tag: task.key,
                                attrs: Vec::new(),
                                text: None,
                            },
                        )
                        .map_err(map_html_edit_err)?;
                    if task.record_result {
                        result_id = encode_html_id(tree, cst_index, id)?;
                    }
                    let child_depth = task.elem_depth + 1;
                    for (mk, mv) in members.into_iter().rev() {
                        let extra = if mk.starts_with('@') || mk == "#text" {
                            0
                        } else if inserted_is_root_html && !is_html_doc_section(&mk) {
                            1
                        } else if let Some(ptag) = parent_table_tag {
                            implicit_table_wrappers(ptag, &mk)
                        } else {
                            0
                        };
                        stack.push(InsertTask {
                            parent: id,
                            pos: HtmlInsertPos::Last,
                            key: mk,
                            value: mv,
                            elem_depth: child_depth + extra,
                            array_depth: 0,
                            record_result: false,
                        });
                    }
                }
                ValueSpec::Raw(raw) => {
                    let id = editor
                        .insert_child(
                            task.parent,
                            task.pos,
                            HtmlChildSpec::Element {
                                tag: task.key,
                                attrs: Vec::new(),
                                text: None,
                            },
                        )
                        .map_err(map_html_edit_err)?;
                    editor.set_inner_html(id, &raw).map_err(map_html_edit_err)?;
                    if task.record_result {
                        result_id = encode_html_id(tree, cst_index, id)?;
                    }
                }
                _ => return Err(EditError::UnspellableValue),
            }
        }
        Ok(result_id)
    }

    pub(super) fn html_set_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        cst_index: &[(u32, NodeId)],
        target: EditTarget<'_>,
        value: ValueSpec,
    ) -> Result<(), EditError> {
        match resolve_target(editor, tree, target)? {
            HtmlTarget::Attr { elem, name } => {
                if !editor.has_attribute(elem, &name) {
                    return Err(EditError::NotFound);
                }
                let val = value_spec_to_attr_string(&value)?;
                editor
                    .set_attribute(elem, &name, &val)
                    .map_err(map_html_edit_err)
            }
            HtmlTarget::Text(elem) => {
                let Some(txt) = value_spec_to_text_string(&value) else {
                    return Err(EditError::UnspellableValue);
                };
                editor.set_text(elem, &txt).map_err(map_html_edit_err)
            }
            HtmlTarget::Element(elem) => {
                if let Some(txt) = value_spec_to_text_string(&value) {
                    return editor.set_text(elem, &txt).map_err(map_html_edit_err);
                }
                if let ValueSpec::Raw(raw) = value {
                    return editor
                        .replace_element(elem, HtmlChildSpec::RawHtml(raw))
                        .map_err(map_html_edit_err);
                }
                if let ValueSpec::Object(members) = value {
                    return apply_object_members(editor, tree, cst_index, elem, &members);
                }
                Err(EditError::UnspellableValue)
            }
        }
    }

    pub(super) fn html_insert_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        cst_index: &[(u32, NodeId)],
        container: EditTarget<'_>,
        pos: Position,
        spec: InsertSpec,
    ) -> Result<NodeId, EditError> {
        let HtmlTarget::Element(parent) = resolve_target(editor, tree, container)? else {
            return Err(EditError::InvalidTarget);
        };
        let hpos = match pos {
            Position::First => HtmlInsertPos::First,
            Position::Last => HtmlInsertPos::Last,
            Position::At(i) => HtmlInsertPos::At(i),
            Position::Before(cid) => {
                let nid = cid.as_node().ok_or(EditError::InvalidTarget)?;
                HtmlInsertPos::Before(decode_html_id(tree, nid)?)
            }
            Position::After(cid) => {
                let nid = cid.as_node().ok_or(EditError::InvalidTarget)?;
                HtmlInsertPos::After(decode_html_id(tree, nid)?)
            }
        };
        match spec {
            InsertSpec::Member { key, value } => with_html_rollback(editor, |ed| {
                insert_member_into(ed, tree, cst_index, parent, hpos, &key, value)
            }),
            InsertSpec::Raw(raw) => {
                let id = editor
                    .insert_child(parent, hpos, HtmlChildSpec::RawHtml(raw))
                    .map_err(map_html_edit_err)?;
                encode_html_id(tree, cst_index, id)
            }
            InsertSpec::Item(value) => {
                if let Some(txt) = value_spec_to_text_string(&value) {
                    let id = editor
                        .insert_child(parent, hpos, HtmlChildSpec::Text(txt))
                        .map_err(map_html_edit_err)?;
                    return encode_html_id(tree, cst_index, id);
                }
                if let ValueSpec::Raw(raw) = value {
                    let id = editor
                        .insert_child(parent, hpos, HtmlChildSpec::RawHtml(raw))
                        .map_err(map_html_edit_err)?;
                    return encode_html_id(tree, cst_index, id);
                }
                Err(EditError::UnspellableValue)
            }
        }
    }

    pub(super) fn html_delete_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        target: EditTarget<'_>,
    ) -> Result<(), EditError> {
        match resolve_target(editor, tree, target)? {
            HtmlTarget::Attr { elem, name } => editor
                .remove_attribute(elem, &name)
                .map_err(map_html_edit_err),
            HtmlTarget::Element(elem) => editor.remove_element(elem).map_err(map_html_edit_err),
            HtmlTarget::Text(elem) => editor.set_text(elem, "").map_err(map_html_edit_err),
        }
    }

    pub(super) fn html_rename_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        target: EditTarget<'_>,
        new_key: &str,
    ) -> Result<(), EditError> {
        match resolve_target(editor, tree, target)? {
            HtmlTarget::Attr { elem, name } => editor
                .rename_attribute(elem, &name, new_key)
                .map_err(map_html_edit_err),
            HtmlTarget::Element(elem) => editor
                .rename_element(elem, new_key)
                .map_err(map_html_edit_err),
            HtmlTarget::Text(_) => Err(EditError::InvalidTarget),
        }
    }

    pub(super) fn html_reorder_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        container: EditTarget<'_>,
        new_order: &[usize],
    ) -> Result<(), EditError> {
        let HtmlTarget::Element(elem) = resolve_target(editor, tree, container)? else {
            return Err(EditError::InvalidTarget);
        };
        editor
            .reorder_children(elem, new_order)
            .map_err(map_html_edit_err)
    }

    pub(super) fn html_replace_raw_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        target: EditTarget<'_>,
        raw: &str,
    ) -> Result<(), EditError> {
        match resolve_target(editor, tree, target)? {
            HtmlTarget::Element(elem) => editor
                .replace_element(elem, HtmlChildSpec::RawHtml(String::from(raw)))
                .map_err(map_html_edit_err),
            HtmlTarget::Text(elem) => editor.set_inner_html(elem, raw).map_err(map_html_edit_err),
            HtmlTarget::Attr { .. } => Err(EditError::InvalidTarget),
        }
    }

    pub(super) fn html_set_fact_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        target: EditTarget<'_>,
        fact: FactEdit,
    ) -> Result<(), EditError> {
        let HtmlTarget::Element(elem) = resolve_target(editor, tree, target)? else {
            return Err(EditError::InvalidTarget);
        };
        match fact {
            FactEdit::XmlAttr { name, value } => editor
                .set_attribute(elem, &name, &value)
                .map_err(map_html_edit_err),
            _ => Err(EditError::InvalidTarget),
        }
    }

    pub(super) fn html_delete_fact_target(
        editor: &mut HtmlEditor,
        tree: &CstTree,
        target: EditTarget<'_>,
        selector: FactSelector,
    ) -> Result<(), EditError> {
        let HtmlTarget::Element(elem) = resolve_target(editor, tree, target)? else {
            return Err(EditError::InvalidTarget);
        };
        match selector {
            FactSelector::XmlAttr(name) => editor
                .remove_attribute(elem, &name)
                .map_err(map_html_edit_err),
            _ => Err(EditError::InvalidTarget),
        }
    }

    pub(super) fn html_commit_session(
        hs: &HtmlSessionState,
        opts: EditOptions,
    ) -> Result<CommitResult, EditError> {
        let committed = if opts.verify {
            hs.editor.commit_verified()
        } else {
            hs.editor.commit()
        }
        .map_err(map_html_edit_err)?;

        let target_fmt = opts.target_format.unwrap_or(FormatId::Html);
        if target_fmt != FormatId::Html {
            let (tape, facts) = crate::formats::html::parse_html(&committed.bytes)
                .map_err(|_| EditError::InvalidResult)?;
            let (out, dropped) = super::write_tape_to_format(&tape, facts.as_ref(), target_fmt)?;
            let edits = if out == hs.editor.source() {
                Vec::new()
            } else {
                alloc::vec![TextEdit {
                    start: 0,
                    end: hs.editor.source().len(),
                    replacement: out.clone(),
                }]
            };
            return Ok(CommitResult {
                bytes: out,
                edits,
                dropped,
                unshared: Vec::new(),
                encoding: hs.encoding,
            });
        }

        let edits = committed
            .splices
            .into_iter()
            .map(|sp| TextEdit {
                start: sp.start,
                end: sp.end,
                replacement: sp.replacement,
            })
            .collect();
        Ok(CommitResult {
            bytes: committed.bytes,
            edits,
            dropped: FactMask::NONE,
            unshared: Vec::new(),
            encoding: hs.encoding,
        })
    }
}

#[cfg(feature = "fmt-html")]
use html_bridge::{
    html_commit_session, html_delete_fact_target, html_delete_target, html_insert_target,
    html_rename_target, html_reorder_target, html_replace_raw_target, html_resolve_child_id,
    html_set_fact_target, html_set_target, map_html_edit_err,
};

#[cfg(feature = "fmt-markdown")]
mod markdown_bridge {
    use alloc::boxed::Box;
    use alloc::vec::Vec;

    use crate::formats::markdown::cst::{
        FrontmatterInfo, MdTarget, apply_md_delete, apply_md_delete_fact, apply_md_insert,
        apply_md_set, apply_md_set_fact, frontmatter_body_bytes, frontmatter_info,
        insert_new_frontmatter, markdown_driver, md_target_node, resolve_md_path,
        set_frontmatter_body, set_frontmatter_lang,
    };
    #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
    use crate::formats::markdown::cst::{
        surgical_fm_delete, surgical_fm_has_key, surgical_fm_insert, surgical_fm_set,
    };
    use crate::model::cst::SyntaxKind as SK;
    use crate::model::cst::driver::{
        EditStep, FactEdit, FactSelector, InsertSpec, Position, ValueSpec, parse_canonical_index,
    };
    use crate::model::cst::layout::EditError;
    use crate::model::cst::tree::{ChildId, CstTree, NodeId};
    use crate::model::cst::trivia::CommentPolicy;
    use crate::model::format::FormatId;

    use super::{EditOptions, EditSession, EditTarget, InnerFmState};

    #[inline]
    fn fm_subpath<'a>(steps: &'a [EditStep<'a>]) -> Option<&'a [EditStep<'a>]> {
        if steps.first() == Some(&EditStep::Key("frontmatter")) {
            let rest = &steps[1..];
            if !rest.is_empty()
                && !matches!(
                    rest[0],
                    EditStep::Key("#text" | "@lang") | EditStep::Attr("lang")
                )
            {
                return Some(rest);
            }
        }
        None
    }

    #[inline]
    fn inner_fm_format(lang: &str) -> Option<FormatId> {
        match lang {
            #[cfg(feature = "fmt-yaml")]
            "yaml" => Some(FormatId::Yaml),
            #[cfg(feature = "fmt-config")]
            "toml" => Some(FormatId::Toml),
            #[cfg(feature = "fmt-json")]
            "json" => Some(FormatId::Json),
            _ => None,
        }
    }

    fn is_yaml_blank_or_comment_only(body: &[u8]) -> bool {
        let Ok(s) = core::str::from_utf8(body) else {
            return false;
        };
        s.lines().all(|l| {
            let t = l.trim_start_matches([' ', '\t']);
            t.is_empty() || t.starts_with('#')
        })
    }

    /// Opens or reuses the lazily cached inner frontmatter [`EditSession`] for `session`.
    /// Returns `Ok(None)` when no inner CST driver is enabled for the frontmatter language.
    fn run_inner_fm<R>(
        session: &mut EditSession,
        allow_empty_seed: bool,
        mutates: bool,
        op: impl FnOnce(&mut EditSession) -> Result<R, EditError>,
    ) -> Result<Option<(FrontmatterInfo, R)>, EditError> {
        let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
        let Some(inner_fmt) = inner_fm_format(info.lang) else {
            return Ok(None);
        };
        let policy = session.comment_policy;
        let edit_anchors = session.edit_anchors;

        let reuse = session.inner_fm.as_ref().is_some_and(|st| st.info == info);
        let mut seeded_yaml = false;
        if !reuse {
            let body = frontmatter_body_bytes(&session.tree, info);
            let is_blank = body.iter().all(|b| b.is_ascii_whitespace());
            let is_comment_only_yaml =
                inner_fmt == FormatId::Yaml && is_yaml_blank_or_comment_only(&body);
            let mut preserved_prefix = Vec::new();
            let inner = if (is_blank || is_comment_only_yaml) && allow_empty_seed {
                match inner_fmt {
                    FormatId::Yaml => {
                        seeded_yaml = true;
                        if !is_blank {
                            preserved_prefix = body;
                            if !preserved_prefix.ends_with(b"\n")
                                && !preserved_prefix.ends_with(b"\r")
                            {
                                preserved_prefix.extend_from_slice(info.eol);
                            }
                        }
                        let mut seeded = Vec::with_capacity(23 + info.eol.len());
                        seeded.extend_from_slice(b"__stury_fm_seed__: null");
                        seeded.extend_from_slice(info.eol);
                        EditSession::parse(&seeded, inner_fmt)?
                    }
                    FormatId::Json => {
                        let mut seeded = Vec::with_capacity(2 + info.eol.len());
                        seeded.extend_from_slice(b"{}");
                        seeded.extend_from_slice(info.eol);
                        EditSession::parse(&seeded, inner_fmt)?
                    }
                    _ => EditSession::parse(&body, inner_fmt)?,
                }
            } else {
                if (is_blank || is_comment_only_yaml) && inner_fmt != FormatId::Toml {
                    return Err(EditError::NotFound);
                }
                EditSession::parse(&body, inner_fmt)?
            };
            session.inner_fm = Some(InnerFmState {
                session: Box::new(inner),
                info,
                preserved_prefix,
                dirty: false,
            });
        }

        let st = session.inner_fm.as_mut().unwrap();
        st.session.set_comment_policy(policy);
        st.session.set_edit_anchors(edit_anchors);
        let res = op(&mut st.session);
        match res {
            Ok(val) => {
                if seeded_yaml {
                    st.session.delete_with_policy(
                        EditTarget::Path(&[EditStep::Key("__stury_fm_seed__")]),
                        CommentPolicy::PreserveDetached,
                    )?;
                }
                if mutates {
                    st.dirty = true;
                }
                Ok(Some((info, val)))
            }
            Err(e) => {
                if seeded_yaml {
                    session.inner_fm = None;
                }
                Err(e)
            }
        }
    }

    /// Flushes any dirty cached `inner_fm` session back into `session.tree` once.
    pub(super) fn md_flush_inner_fm(
        session: &mut EditSession,
        policy: CommentPolicy,
        edit_anchors: bool,
    ) -> Result<(), EditError> {
        let Some(mut st) = session.inner_fm.take() else {
            return Ok(());
        };
        if !st.dirty {
            return Ok(());
        }
        let committed = st.session.commit(EditOptions {
            comment_policy: policy,
            edit_anchors,
            ..Default::default()
        })?;
        session.pending_unshared.extend(committed.unshared);
        let mut final_body = st.preserved_prefix;
        final_body.extend_from_slice(&committed.bytes);
        set_frontmatter_body(&mut session.tree, st.info, final_body)
    }

    fn dispatch_md_path<T>(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        arg: T,
        flush_outer_fm: bool,
        fm_op: impl FnOnce(&mut EditSession, &[EditStep<'_>], T) -> Result<(), EditError>,
        fallback_op: impl FnOnce(&mut CstTree, FrontmatterInfo, &str, T) -> Result<(), EditError>,
        cst_op: impl FnOnce(&mut CstTree, MdTarget, T) -> Result<(), EditError>,
    ) -> Result<(), EditError> {
        if let Some(rest) = fm_subpath(steps) {
            let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
            if inner_fm_format(info.lang).is_some() {
                let _ = run_inner_fm(session, false, true, |s| fm_op(s, rest, arg))?;
                return Ok(());
            }
            if let [EditStep::Key(k)] = rest {
                return fallback_op(&mut session.tree, info, k, arg);
            }
            return Err(EditError::InvalidTarget);
        }
        if steps.first() == Some(&EditStep::Key("frontmatter")) {
            let is_lang = flush_outer_fm
                || matches!(
                    steps.get(1),
                    Some(EditStep::Key("@lang") | EditStep::Attr("lang"))
                );
            if is_lang {
                md_flush_inner_fm(session, session.comment_policy, session.edit_anchors)?;
            } else {
                session.inner_fm = None;
            }
        }
        let target = resolve_md_path(&session.tree, steps)?;
        cst_op(&mut session.tree, target, arg)
    }

    #[inline]
    fn no_fm_fallback<T>(
        _: &mut CstTree,
        _: FrontmatterInfo,
        _: &str,
        _: T,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }

    pub(super) fn md_resolve_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
    ) -> Result<ChildId, EditError> {
        if let Some(rest) = fm_subpath(steps) {
            if let Some((info, _)) =
                run_inner_fm(session, false, false, |s| s.resolve(EditTarget::Path(rest)))?
            {
                return Ok(ChildId::node(info.fm_node)?);
            }
            #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
            if let [EditStep::Key(k)] = rest {
                let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
                if surgical_fm_has_key(&session.tree, info, k) {
                    return Ok(ChildId::node(info.fm_node)?);
                }
            }
            return Err(EditError::NotFound);
        }
        let target = resolve_md_path(&session.tree, steps)?;
        let nid = md_target_node(&session.tree, target)?;
        Ok(ChildId::node(nid)?)
    }

    pub(super) fn md_set_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        value: ValueSpec,
    ) -> Result<(), EditError> {
        // Route structured `ValueSpec::Object` updates on `.frontmatter` through `inner_fm`
        // so YAML 1.1 quoting / TOML / JSON formatting are never bypassed.
        if steps == [EditStep::Key("frontmatter")]
            && let ValueSpec::Object(members) = value
        {
            let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
            if inner_fm_format(info.lang).is_some() {
                return session.transaction(|session| {
                    let mut rest_members = Vec::new();
                    for (k, v) in members {
                        if k == "#text" {
                            session.inner_fm = None;
                            let target = resolve_md_path(
                                &session.tree,
                                &[EditStep::Key("frontmatter"), EditStep::Key("#text")],
                            )?;
                            apply_md_set(&mut session.tree, target, v)?;
                        } else if k == "@lang" {
                            md_flush_inner_fm(
                                session,
                                session.comment_policy,
                                session.edit_anchors,
                            )?;
                            let ValueSpec::String(s) = v else {
                                return Err(EditError::UnspellableValue);
                            };
                            set_frontmatter_lang(&mut session.tree, info.fm_node, &s)?;
                        } else if !k.starts_with('@') {
                            rest_members.push((k, v));
                        }
                    }
                    if !rest_members.is_empty() {
                        run_inner_fm(session, true, true, |s| {
                            for (k, v) in rest_members {
                                s.set_path(&[EditStep::Key(&k)], v, false)?;
                            }
                            Ok(())
                        })?;
                    }
                    Ok(())
                });
            }
            let target = resolve_md_path(&session.tree, steps)?;
            return apply_md_set(&mut session.tree, target, ValueSpec::Object(members));
        }

        dispatch_md_path(
            session,
            steps,
            value,
            false,
            |s, rest, v| s.set(EditTarget::Path(rest), v),
            |tree, info, k, v| {
                #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
                {
                    surgical_fm_set(tree, info, k, &v)
                }
                #[cfg(all(feature = "fmt-yaml", feature = "fmt-config"))]
                {
                    no_fm_fallback(tree, info, k, v)
                }
            },
            apply_md_set,
        )
    }

    pub(super) fn md_insert_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        pos: Position,
        spec: InsertSpec,
    ) -> Result<NodeId, EditError> {
        // Creating a brand-new YAML frontmatter block from `ValueSpec::Object` uses document EOL
        // and routes keys through YAML CST (when `fmt-yaml` is enabled) so YAML 1.1 quoting applies.
        if steps.is_empty()
            && matches!(
                &spec,
                InsertSpec::Member {
                    key,
                    value: ValueSpec::Object(_),
                } if key == "frontmatter"
            )
            && inner_fm_format("yaml").is_some()
        {
            let InsertSpec::Member {
                value: ValueSpec::Object(members),
                ..
            } = spec
            else {
                unreachable!()
            };
            let mut fm_nid = NodeId::NONE;
            session.transaction(|session| {
                fm_nid = insert_new_frontmatter(&mut session.tree, "yaml", Vec::new())?;
                if !members.is_empty() {
                    run_inner_fm(session, true, true, |s| {
                        for (mk, mv) in members {
                            let _ = s.insert(
                                EditTarget::Path(&[]),
                                Position::Last,
                                InsertSpec::Member { key: mk, value: mv },
                            )?;
                        }
                        Ok(())
                    })?;
                }
                Ok::<(), EditError>(())
            })?;
            return Ok(fm_nid);
        }

        if steps.first() == Some(&EditStep::Key("frontmatter")) {
            let rest = &steps[1..];
            if rest.is_empty()
                || !matches!(
                    rest[0],
                    EditStep::Key("#text" | "@lang") | EditStep::Attr("lang")
                )
            {
                let info = frontmatter_info(&session.tree).ok_or(EditError::NotFound)?;
                if inner_fm_format(info.lang).is_some() {
                    let _ = run_inner_fm(session, rest.is_empty(), true, |s| {
                        let is_seq = s
                            .resolve(EditTarget::Path(rest))
                            .ok()
                            .and_then(|c| c.as_node())
                            .and_then(|n| s.tree().kind_of(n))
                            .is_some_and(|k| matches!(k, SK::ARRAY | SK::SEQUENCE));
                        if is_seq && let InsertSpec::Member { key, value } = spec {
                            let seq_pos = if key == "-" {
                                Position::Last
                            } else if let Some(idx) = parse_canonical_index(&key) {
                                Position::At(idx)
                            } else {
                                return Err(EditError::InvalidTarget);
                            };
                            let _ =
                                s.insert(EditTarget::Path(rest), seq_pos, InsertSpec::Item(value))?;
                            return Ok(());
                        }
                        let _ = s.insert(EditTarget::Path(rest), pos, spec)?;
                        Ok(())
                    })?;
                    return Ok(info.fm_node);
                }
                #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
                if rest.is_empty()
                    && let InsertSpec::Member { key, value } = spec
                {
                    surgical_fm_insert(&mut session.tree, info, &key, &value)?;
                    return Ok(info.fm_node);
                }
                return Err(EditError::InvalidTarget);
            }
        }
        let target = resolve_md_path(&session.tree, steps)?;
        apply_md_insert(&mut session.tree, target, pos, spec)
    }

    pub(super) fn md_delete_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        policy: CommentPolicy,
    ) -> Result<(), EditError> {
        dispatch_md_path(
            session,
            steps,
            policy,
            false,
            |s, rest, pol| s.delete_with_policy(EditTarget::Path(rest), pol),
            |tree, info, k, pol| {
                #[cfg(not(all(feature = "fmt-yaml", feature = "fmt-config")))]
                {
                    let _ = pol;
                    surgical_fm_delete(tree, info, k)
                }
                #[cfg(all(feature = "fmt-yaml", feature = "fmt-config"))]
                {
                    no_fm_fallback(tree, info, k, pol)
                }
            },
            |tree, target, _| apply_md_delete(tree, target),
        )
    }

    pub(super) fn md_rename_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        new_key: &str,
    ) -> Result<(), EditError> {
        dispatch_md_path(
            session,
            steps,
            new_key,
            false,
            |s, rest, nk| s.rename(EditTarget::Path(rest), nk),
            no_fm_fallback,
            |tree, target, nk| {
                let nid = md_target_node(tree, target)?;
                markdown_driver().rename(tree, ChildId::node(nid)?, nk)
            },
        )
    }

    pub(super) fn md_replace_raw_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        raw: &str,
    ) -> Result<(), EditError> {
        dispatch_md_path(
            session,
            steps,
            raw,
            false,
            |s, rest, r| s.replace_raw(EditTarget::Path(rest), r),
            no_fm_fallback,
            |tree, target, r| {
                let nid = md_target_node(tree, target)?;
                markdown_driver().replace_raw(tree, ChildId::node(nid)?, r)
            },
        )
    }

    pub(super) fn md_set_fact_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        fact: FactEdit,
    ) -> Result<(), EditError> {
        dispatch_md_path(
            session,
            steps,
            fact,
            true,
            |s, rest, f| s.set_fact(EditTarget::Path(rest), f),
            no_fm_fallback,
            apply_md_set_fact,
        )
    }

    pub(super) fn md_delete_fact_path(
        session: &mut EditSession,
        steps: &[EditStep<'_>],
        selector: FactSelector,
    ) -> Result<(), EditError> {
        dispatch_md_path(
            session,
            steps,
            selector,
            true,
            |s, rest, sel| s.delete_fact(EditTarget::Path(rest), sel),
            no_fm_fallback,
            apply_md_delete_fact,
        )
    }
}

#[cfg(feature = "fmt-markdown")]
use markdown_bridge::{
    md_delete_fact_path, md_delete_path, md_flush_inner_fm, md_insert_path, md_rename_path,
    md_replace_raw_path, md_resolve_path, md_set_fact_path, md_set_path,
};

#[cfg(all(test, feature = "fmt-markdown"))]
mod markdown_tests {
    use super::*;

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn edit_session_markdown_yaml_frontmatter_preserves_comments_and_prose() {
        let md = concat!(
            "---\n",
            "# Header comment\n",
            "title: Original Title\n",
            "draft: true\n",
            "meta:\n",
            "  author: Ada\n",
            "  version: 1\n",
            "tags:\n",
            "  - rust\n",
            "  - markdown\n",
            "---\n\n",
            "# Untouched Heading\n\n",
            "Every byte of *this* prose   stays  verbatim!\n",
        );
        let mut s = EditSession::parse(md.as_bytes(), FormatId::Markdown).expect("parse");
        s.set(
            EditTarget::Path(&[EditStep::Key("frontmatter"), EditStep::Key("title")]),
            ValueSpec::String(String::from("Updated Title")),
        )
        .expect("set title");
        s.set(
            EditTarget::Path(&[
                EditStep::Key("frontmatter"),
                EditStep::Key("meta"),
                EditStep::Key("version"),
            ]),
            ValueSpec::Int(2),
        )
        .expect("set nested version");
        s.set(
            EditTarget::Path(&[
                EditStep::Key("frontmatter"),
                EditStep::Key("tags"),
                EditStep::Index(1),
            ]),
            ValueSpec::String(String::from("cst")),
        )
        .expect("set tag");
        s.insert(
            EditTarget::Path(&[EditStep::Key("frontmatter")]),
            Position::Last,
            InsertSpec::Member {
                key: String::from("published"),
                value: ValueSpec::Bool(true),
            },
        )
        .expect("insert published");
        s.delete(EditTarget::Path(&[
            EditStep::Key("frontmatter"),
            EditStep::Key("draft"),
        ]))
        .expect("delete draft");

        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("commit verified");
        let out = core::str::from_utf8(&res.bytes).unwrap();
        assert!(
            out.contains("# Header comment\n"),
            "lost YAML comment:\n{out}"
        );
        assert!(out.contains("title: Updated Title\n"), "{out}");
        assert!(out.contains("version: 2\n"), "{out}");
        assert!(out.contains("- cst\n"), "{out}");
        assert!(out.contains("published: true\n"), "{out}");
        assert!(!out.contains("draft:"), "{out}");
        let body_marker =
            "\n# Untouched Heading\n\nEvery byte of *this* prose   stays  verbatim!\n";
        assert!(out.ends_with(body_marker), "prose modified:\n{out}");
    }

    #[cfg(feature = "fmt-config")]
    #[test]
    fn edit_session_markdown_toml_frontmatter_edit_insert_delete() {
        let md = concat!(
            "+++\n",
            "# TOML comment\n",
            "title = \"Old\"\n",
            "draft = true\n",
            "+++\n\n",
            "# Body\n\n",
            "Keep this prose byte-for-byte.\n",
        );
        let mut s = EditSession::parse(md.as_bytes(), FormatId::Markdown).expect("parse");
        s.set(
            EditTarget::Path(&[EditStep::Key("frontmatter"), EditStep::Key("title")]),
            ValueSpec::String(String::from("New")),
        )
        .expect("set toml title");
        s.insert(
            EditTarget::Path(&[EditStep::Key("frontmatter")]),
            Position::Last,
            InsertSpec::Member {
                key: String::from("weight"),
                value: ValueSpec::Int(10),
            },
        )
        .expect("insert weight");
        s.delete(EditTarget::Path(&[
            EditStep::Key("frontmatter"),
            EditStep::Key("draft"),
        ]))
        .expect("delete draft");
        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("commit verified");
        let out = core::str::from_utf8(&res.bytes).unwrap();
        assert!(out.contains("# TOML comment\n"), "{out}");
        assert!(out.contains("title = \"New\""), "{out}");
        assert!(out.contains("weight = 10"), "{out}");
        assert!(!out.contains("draft"), "{out}");
        assert!(
            out.ends_with("\n+++\n\n# Body\n\nKeep this prose byte-for-byte.\n"),
            "{out}"
        );
    }

    #[test]
    fn edit_session_markdown_batch_rollback_patch_and_merge() {
        let base = concat!(
            "---\n",
            "title: Guide\n",
            "---\n\n",
            "# Overview\n\n",
            "See [Docs](https://old.example) for info.\n\n",
            "- [ ] Task A\n",
            "- [ ] Task B\n\n",
            "| Item | State |\n",
            "| --- | --- |\n",
            "| Core | Todo |\n\n",
            "## Notes\n\n",
            "Untouched prose with  extra  spaces.\n",
        );

        // 1. Transaction / apply_batch rollback leaves zero edits.
        let mut s = EditSession::parse(base.as_bytes(), FormatId::Markdown).unwrap();
        assert!(
            s.apply_batch(&[
                BatchEditOp::Set {
                    path: &[EditStep::Key("tasks"), EditStep::Index(0)],
                    value: ValueSpec::Bool(true),
                },
                BatchEditOp::Set {
                    path: &[EditStep::Key("sections"), EditStep::Key("nonexistent")],
                    value: ValueSpec::String(String::from("nope")),
                },
            ])
            .is_err()
        );
        let clean = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(clean.bytes, base.as_bytes());
        assert!(clean.edits.is_empty());

        // 2. RFC 6902 patch across frontmatter, table, task, link, and section.
        let ops = vec![
            crate::ops::diff::DiffOp::Replace {
                path: String::from("/frontmatter/title"),
                old_value: None,
                value: crate::ops::diff::DiffValue::String(String::from("Guide v2")),
            },
            crate::ops::diff::DiffOp::Replace {
                path: String::from("/links/0/href"),
                old_value: None,
                value: crate::ops::diff::DiffValue::String(String::from("https://new.example")),
            },
            crate::ops::diff::DiffOp::Replace {
                path: String::from("/tasks/1"),
                old_value: None,
                value: crate::ops::diff::DiffValue::Bool(true),
            },
            crate::ops::diff::DiffOp::Replace {
                path: String::from("/tables/0/rows/0/State"),
                old_value: None,
                value: crate::ops::diff::DiffValue::String(String::from("Done")),
            },
        ];
        let patched = crate::ops::diff::apply_patch_cst(
            base.as_bytes(),
            FormatId::Markdown,
            &ops,
            EditOptions {
                verify: true,
                ..Default::default()
            },
        )
        .expect("patch markdown");
        let patched_s = core::str::from_utf8(&patched.bytes).unwrap();
        assert!(patched_s.contains("title: Guide v2\n"), "{patched_s}");
        assert!(
            patched_s.contains("See [Docs](https://new.example) for info."),
            "{patched_s}"
        );
        assert!(
            patched_s.contains("- [ ] Task A\n- [x] Task B\n"),
            "{patched_s}"
        );
        assert!(patched_s.contains("| Core | Done |\n"), "{patched_s}");
        assert!(
            patched_s.ends_with("## Notes\n\nUntouched prose with  extra  spaces.\n"),
            "{patched_s}"
        );

        // 3. 3-way guarded lossless CST merge combining non-conflicting ours + theirs edits!
        let ours = base.replace("| Core | Todo |", "| Core | Shipped |");
        let theirs = base
            .replace("https://old.example", "https://merged.example")
            .replace("- [ ] Task B", "- [x] Task B");
        let merged = crate::ops::diff::merge_cst(
            base.as_bytes(),
            ours.as_bytes(),
            theirs.as_bytes(),
            FormatId::Markdown,
            &crate::ops::diff::MergeOptions {
                edit_options: EditOptions {
                    verify: true,
                    ..Default::default()
                },
                ..Default::default()
            },
        )
        .expect("merge markdown");
        let crate::ops::diff::MergeResult::Clean(merged_bytes) = merged else {
            panic!("expected Clean merge, got {merged:?}");
        };
        let merged_s = core::str::from_utf8(&merged_bytes).unwrap();
        assert!(merged_s.contains("| Core | Shipped |"), "{merged_s}");
        assert!(merged_s.contains("https://merged.example"), "{merged_s}");
        assert!(
            merged_s.contains("- [ ] Task A\n- [x] Task B\n"),
            "{merged_s}"
        );
        assert!(
            merged_s.ends_with("## Notes\n\nUntouched prose with  extra  spaces.\n"),
            "{merged_s}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn edit_session_markdown_comment_only_fm_crlf_creation_yaml11_and_cached_batch() {
        // 1. Comment-only YAML frontmatter (via `#text` or after deleting last key) preserves
        //    comments cleanly when inserting the first key through `run_inner_fm`.
        let doc = "---\n# Keep this header comment\ndraft: true\n---\n\n# Body\n\nProse.\n";
        let mut s = EditSession::parse(doc.as_bytes(), FormatId::Markdown).unwrap();
        // Reset body to comment-only (`# Keep this header comment\n`), clearing `inner_fm`.
        s.set(
            EditTarget::Path(&[EditStep::Key("frontmatter"), EditStep::Key("#text")]),
            ValueSpec::String(String::from("# Keep this header comment\n")),
        )
        .expect("set comment-only fm body");
        assert!(
            s.resolve(EditTarget::Path(&[
                EditStep::Key("frontmatter"),
                EditStep::Key("title"),
            ]))
            .is_err()
        );
        s.insert(
            EditTarget::Path(&[EditStep::Key("frontmatter")]),
            Position::Last,
            InsertSpec::Member {
                key: String::from("title"),
                value: ValueSpec::String(String::from("Hello")),
            },
        )
        .expect("insert first key into comment-only yaml fm");
        // Cached `inner_fm` sees the newly inserted key immediately via `resolve` and `project_tape`!
        assert!(
            s.resolve(EditTarget::Path(&[
                EditStep::Key("frontmatter"),
                EditStep::Key("title"),
            ]))
            .is_ok()
        );
        let (tape, _, _) = s.project_tape().expect("project dirty inner_fm");
        assert!(!tape.nodes().is_empty());
        // Second frontmatter edit reuses the same cached `inner_fm` and quotes YAML 1.1 `"yes"`.
        s.insert(
            EditTarget::Path(&[EditStep::Key("frontmatter")]),
            Position::Last,
            InsertSpec::Member {
                key: String::from("confirm"),
                value: ValueSpec::String(String::from("yes")),
            },
        )
        .expect("insert yaml 1.1 scalar");
        // Transaction rollback on dirty cached `inner_fm` restores prior state cleanly.
        assert!(
            s.transaction::<EditError>(|tx| {
                tx.set(
                    EditTarget::Path(&[EditStep::Key("frontmatter"), EditStep::Key("title")]),
                    ValueSpec::String(String::from("Rolled Back")),
                )?;
                Err(EditError::NotFound)
            })
            .is_err()
        );
        let committed = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("commit verified");
        let out = core::str::from_utf8(&committed.bytes).unwrap();
        assert!(out.contains("# Keep this header comment\n"), "{out}");
        assert!(out.contains("title: Hello\n"), "{out}");
        assert!(!out.contains("Rolled Back"), "{out}");
        assert!(
            out.contains("confirm: \"yes\"\n") || out.contains("confirm: 'yes'\n"),
            "YAML 1.1 string 'yes' must be quoted:\n{out}"
        );
        assert!(out.ends_with("\n---\n\n# Body\n\nProse.\n"), "{out}");

        // 2. Creating new frontmatter on a CRLF document uses `\r\n` throughout + YAML 1.1 quoting.
        let crlf_doc = "# Title\r\n\r\nBody prose.\r\n";
        let mut s_crlf = EditSession::parse(crlf_doc.as_bytes(), FormatId::Markdown).unwrap();
        s_crlf
            .insert(
                EditTarget::Path(&[]),
                Position::First,
                InsertSpec::Member {
                    key: String::from("frontmatter"),
                    value: ValueSpec::Object(vec![
                        (
                            String::from("title"),
                            ValueSpec::String(String::from("Doc")),
                        ),
                        (String::from("flag"), ValueSpec::String(String::from("yes"))),
                    ]),
                },
            )
            .expect("insert new crlf frontmatter");
        let res_crlf = s_crlf
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("commit crlf fm");
        let out_crlf = core::str::from_utf8(&res_crlf.bytes).unwrap();
        assert!(out_crlf.starts_with("---\r\n"), "{out_crlf:?}");
        assert!(out_crlf.contains("title: Doc\r\n"), "{out_crlf:?}");
        assert!(
            out_crlf.contains("flag: \"yes\"\r\n") || out_crlf.contains("flag: 'yes'\r\n"),
            "{out_crlf:?}"
        );
        assert!(
            out_crlf.ends_with("---\r\n\r\n# Title\r\n\r\nBody prose.\r\n"),
            "{out_crlf:?}"
        );
        // Ensure zero bare `\n` (every `\n` is preceded by `\r`).
        assert!(
            !out_crlf
                .as_bytes()
                .iter()
                .enumerate()
                .any(|(i, &b)| b == b'\n' && (i == 0 || out_crlf.as_bytes()[i - 1] != b'\r')),
            "found bare LF in CRLF document:\n{out_crlf:?}"
        );
    }
}

#[cfg(all(test, feature = "fmt-html"))]
mod html_tests {
    use super::*;

    #[test]
    fn edit_session_html_lossless_attrs_text_delete_and_insert() {
        let html = concat!(
            "<!DOCTYPE html>\n",
            "<html>\n",
            "<body>\n",
            "  <!-- keep -->\n",
            "  <ul>\n",
            "    <li>one\n",
            "    <li>two\n",
            "  </ul>\n",
            "  <a class=\"ad\" href='/old'>Buy</a>\n",
            "  <script>if (a < b) {}</script>\n",
            "</body>\n",
            "</html>\n",
        );

        let mut s = EditSession::parse(html.as_bytes(), FormatId::Html).expect("parse html");
        // Update href via XML-style EditStep::Attr (preserving single quotes!)
        s.set(
            EditTarget::Path(&[
                EditStep::Key("html"),
                EditStep::Key("body"),
                EditStep::Key("a"),
                EditStep::Attr("href"),
            ]),
            ValueSpec::String(String::from("/sale")),
        )
        .expect("set href");
        // Add new attr via XML-style FactEdit::XmlAttr
        s.set_fact(
            EditTarget::Path(&[
                EditStep::Key("html"),
                EditStep::Key("body"),
                EditStep::Key("a"),
            ]),
            FactEdit::XmlAttr {
                name: String::from("rel"),
                value: String::from("noopener"),
            },
        )
        .expect("set_fact rel");
        // Remove class attr via @class path convention
        s.delete(EditTarget::Path(&[
            EditStep::Key("html"),
            EditStep::Key("body"),
            EditStep::Key("a"),
            EditStep::Key("@class"),
        ]))
        .expect("del @class");
        // Update element text
        s.set(
            EditTarget::Path(&[
                EditStep::Key("html"),
                EditStep::Key("body"),
                EditStep::Key("a"),
            ]),
            ValueSpec::String(String::from("Shop & Save")),
        )
        .expect("set text");

        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .expect("commit");
        let out = core::str::from_utf8(&res.bytes).unwrap();
        let expected = html.replace(
            "<a class=\"ad\" href='/old'>Buy</a>",
            "<a href='/sale' rel=\"noopener\">Shop &amp; Save</a>",
        );
        assert_eq!(out, expected);
    }

    #[test]
    fn edit_session_html_delete_unclosed_li_and_insert_child() {
        let html = "<ul><li>one<li>two<li>three</ul>";
        let mut s = EditSession::parse(html.as_bytes(), FormatId::Html).unwrap();

        // Delete middle unclosed <li> via XML-style repeated-element Index(1)
        s.delete(EditTarget::Path(&[
            EditStep::Key("ul"),
            EditStep::Key("li"),
            EditStep::Index(1),
        ]))
        .unwrap();
        // Insert a new <li> at end
        s.insert(
            EditTarget::Path(&[EditStep::Key("ul")]),
            Position::Last,
            InsertSpec::Member {
                key: String::from("li"),
                value: ValueSpec::String(String::from("four")),
            },
        )
        .unwrap();

        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            core::str::from_utf8(&res.bytes).unwrap(),
            "<ul><li>one<li>three<li>four</li></ul>"
        );
    }

    #[test]
    fn edit_session_html_transaction_rollback_and_fast_commit() {
        let html = b"<div id='x'><a href='/old'>hi</a><script>var a = 1;</script></div>";
        let mut s = EditSession::parse(html, FormatId::Html).unwrap();

        // Batch containing unsafe </script> must roll back atomically!
        assert!(
            s.apply_batch(&[
                BatchEditOp::Set {
                    path: &[
                        EditStep::Key("div"),
                        EditStep::Key("a"),
                        EditStep::Key("@href")
                    ],
                    value: ValueSpec::String(String::from("/new")),
                },
                BatchEditOp::Set {
                    path: &[EditStep::Key("div"), EditStep::Key("script")],
                    value: ValueSpec::String(String::from("</script>")),
                },
            ])
            .is_err()
        );
        assert_eq!(s.commit(EditOptions::default()).unwrap().bytes, html);

        // One-shot try_fast_html_commit succeeds cleanly
        let fast = EditSession::try_fast_html_commit(
            html,
            &[BatchEditOp::Set {
                path: &[
                    EditStep::Key("div"),
                    EditStep::Key("a"),
                    EditStep::Key("@href"),
                ],
                value: ValueSpec::String(String::from("/sale")),
            }],
            EditOptions {
                verify: true,
                ..Default::default()
            },
        )
        .unwrap()
        .expect("fast html commit");
        assert_eq!(
            fast.bytes,
            b"<div id='x'><a href='/sale'>hi</a><script>var a = 1;</script></div>"
        );
    }

    #[test]
    fn edit_session_html_set_path_upsert_attr_and_delete_fact() {
        let html = b"<main><a href='/old'>go</a></main>";
        let mut s = EditSession::parse(html, FormatId::Html).unwrap();

        // Missing attr via set() -> NotFound (matches XML convention)
        assert_eq!(
            s.set(
                EditTarget::Path(&[
                    EditStep::Key("main"),
                    EditStep::Key("a"),
                    EditStep::Attr("target")
                ]),
                ValueSpec::String(String::from("_blank")),
            ),
            Err(EditError::NotFound)
        );
        // Upsert via set_path() creates the missing attribute cleanly
        s.set_path(
            &[
                EditStep::Key("main"),
                EditStep::Key("a"),
                EditStep::Attr("target"),
            ],
            ValueSpec::String(String::from("_blank")),
            false,
        )
        .unwrap();
        // Delete existing attr via XML FactSelector::XmlAttr
        s.delete_fact(
            EditTarget::Path(&[EditStep::Key("main"), EditStep::Key("a")]),
            FactSelector::XmlAttr(String::from("href")),
        )
        .unwrap();
        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            core::str::from_utf8(&res.bytes).unwrap(),
            r#"<main><a target="_blank">go</a></main>"#
        );
    }

    #[test]
    fn edit_session_html_provenance_reorder_and_layout_errors() {
        let html = b"<ul>\n  <li>a</li>\n  <li>b</li>\n  <li>c</li>\n</ul>";
        let mut s = EditSession::parse(html, FormatId::Html).unwrap();

        let (tape, _, prov) = s.project_tape().unwrap();
        assert_eq!(prov.len(), tape.nodes().len());
        assert!(!prov.is_empty());

        // Layout reflow between flow/block is explicitly rejected for HTML markup.
        assert_eq!(
            s.flow_to_block(EditTarget::Path(&[EditStep::Key("ul")]), 2, false),
            Err(EditError::LayoutConflict)
        );
        assert_eq!(
            s.block_to_flow(EditTarget::Path(&[EditStep::Key("ul")])),
            Err(EditError::LayoutConflict)
        );

        s.reorder(EditTarget::Path(&[EditStep::Key("ul")]), &[2, 0, 1])
            .unwrap();
        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            core::str::from_utf8(&res.bytes).unwrap(),
            "<ul>\n  <li>c</li>\n  <li>a</li>\n  <li>b</li>\n</ul>"
        );

        // Edit a child AFTER reordering in the same session (live handles preserved) + second reorder.
        s.set(
            EditTarget::Path(&[EditStep::Key("ul"), EditStep::Key("li"), EditStep::Index(0)]),
            ValueSpec::String(String::from("C!")),
        )
        .unwrap();
        s.reorder(EditTarget::Path(&[EditStep::Key("ul")]), &[1, 0, 2])
            .unwrap();
        let res2 = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            core::str::from_utf8(&res2.bytes).unwrap(),
            "<ul>\n  <li>a</li>\n  <li>C!</li>\n  <li>b</li>\n</ul>"
        );

        // Deleting a middle sibling BEFORE reordering must never resurrect it.
        let mut s_del =
            EditSession::parse(b"<ul><li>1</li><li>2</li><li>3</li></ul>", FormatId::Html).unwrap();
        s_del
            .delete(EditTarget::Path(&[
                EditStep::Key("ul"),
                EditStep::Key("li"),
                EditStep::Index(1),
            ]))
            .unwrap();
        s_del
            .reorder(EditTarget::Path(&[EditStep::Key("ul")]), &[1, 0])
            .unwrap();
        let res_del = s_del
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            core::str::from_utf8(&res_del.bytes).unwrap(),
            "<ul><li>3</li><li>1</li></ul>"
        );

        // Bare fragment provenance skips implicit html/head/body wrappers and aligns div/a/b.
        let frag = EditSession::parse(b"<div><a>1</a><b>2</b></div>", FormatId::Html).unwrap();
        let (ftape, _, fprov) = frag.project_tape().unwrap();
        let mut elem_tags = Vec::new();
        for (idx, n) in ftape.nodes().iter().enumerate() {
            if n.kind() == Some(crate::model::NodeKind::Element) {
                let tag = ftape
                    .raw_bytes(ftape.nodes()[idx + 1])
                    .and_then(|b| core::str::from_utf8(b).ok())
                    .unwrap_or("");
                if matches!(tag, "div" | "a" | "b") {
                    let TapeProvenance::Direct(cid) = fprov[idx] else {
                        panic!("expected Direct provenance");
                    };
                    elem_tags.push((tag, cid.as_node().unwrap()));
                }
            }
        }
        assert_eq!(elem_tags.len(), 3);
        assert_ne!(elem_tags[0].1, elem_tags[1].1);
        assert_ne!(elem_tags[1].1, elem_tags[2].1);

        // Trailing text after `<a>1</a>` inherits parent `<div>`, NOT `<a>`.
        let mut frag_t = EditSession::parse(b"<div><a>1</a>tail</div>", FormatId::Html).unwrap();
        let (tt, _, tp) = frag_t.project_tape().unwrap();
        let (mut div_cid, mut a_cid, mut tail_cid) = (None, None, None);
        for (idx, n) in tt.nodes().iter().enumerate() {
            let TapeProvenance::Direct(cid) = tp[idx] else {
                continue;
            };
            if n.kind() == Some(crate::model::NodeKind::Element) {
                match tt.raw_bytes(tt.nodes()[idx + 1]).unwrap_or(b"") {
                    b"div" => div_cid = Some(cid),
                    b"a" => a_cid = Some(cid),
                    _ => {}
                }
            } else if n.kind() == Some(crate::model::NodeKind::Text)
                && tt.raw_bytes(*n) == Some(b"tail")
            {
                tail_cid = Some(cid);
            }
        }
        assert_eq!(tail_cid, div_cid, "trailing text must map to parent <div>");
        assert_ne!(tail_cid, a_cid);

        // Mutating via `TapeProvenance::Direct(cid)` maps through `CstTree` meta to the exact
        // `HtmlNodeId` (not a raw `NodeId.0` cast!).
        let a_target = EditTarget::Node(a_cid.unwrap());
        frag_t
            .set(a_target, ValueSpec::String(String::from("ONE")))
            .unwrap();
        let out_set = frag_t
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(out_set.bytes, b"<div><a>ONE</a>tail</div>");
        frag_t.delete(a_target).unwrap();
        let out_del = frag_t
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(out_del.bytes, b"<div>tail</div>");
    }

    #[test]
    fn html_unified_api_edit_patch_merge_and_cst_driver() {
        assert!(
            FormatId::Html
                .caps()
                .flags
                .contains(crate::model::format::CapFlags::HAS_CST)
        );
        assert!(
            FormatId::Html
                .caps()
                .flags
                .contains(crate::model::format::CapFlags::WRITE_SORT_KEYS)
        );
        let html = b"<div id='x'><p>hello</p></div>";
        let mut s = crate::edit(html, FormatId::Html).unwrap();
        s.set(
            EditTarget::Path(&[EditStep::Key("div"), EditStep::Key("p")]),
            ValueSpec::String(String::from("world")),
        )
        .unwrap();
        let committed = s.commit(EditOptions::default()).unwrap();
        assert_eq!(committed.bytes, b"<div id='x'><p>world</p></div>");

        let base = b"<html><body><div><a>1</a><b>2</b></div></body></html>";
        let ours = b"<html><body><div><a>10</a><b>2</b></div></body></html>";
        let theirs = b"<html><body><div><a>1</a><b>20</b></div></body></html>";
        let merged = crate::merge(
            base,
            ours,
            theirs,
            FormatId::Html,
            &crate::MergeOptions::default(),
        )
        .unwrap();
        assert_eq!(
            merged,
            crate::MergeResult::Clean(
                b"<html><body><div><a>10</a><b>20</b></div></body></html>".to_vec()
            )
        );

        let patch_ops = [crate::DiffOp::Replace {
            path: String::from("/html/body/div/a"),
            old_value: None,
            value: crate::DiffValue::String(String::from("99")),
        }];
        let patched =
            crate::patch(base, FormatId::Html, &patch_ops, EditOptions::default()).unwrap();
        assert_eq!(
            patched.bytes,
            b"<html><body><div><a>99</a><b>2</b></div></body></html>"
        );
    }

    #[test]
    fn html_batch_consecutive_sets_id_roundtrip_and_move_node_guard() {
        let html = b"<div><a href='/1'>one</a><b id='x'>two</b></div>";
        let ops = [
            BatchEditOp::Set {
                path: &[EditStep::Key("div"), EditStep::Key("a")],
                value: ValueSpec::String(String::from("ONE")),
            },
            BatchEditOp::Set {
                path: &[EditStep::Key("div"), EditStep::Key("b")],
                value: ValueSpec::String(String::from("TWO")),
            },
        ];

        // 2+ consecutive same-depth Set ops via EditSession::parse AND try_fast_html_commit.
        let mut s = EditSession::parse(html, FormatId::Html).unwrap();
        s.apply_batch(&ops).unwrap();
        let res = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(
            res.bytes,
            b"<div><a href='/1'>ONE</a><b id='x'>TWO</b></div>"
        );

        let fast = EditSession::try_fast_html_commit(
            html,
            &ops,
            EditOptions {
                verify: true,
                ..Default::default()
            },
        )
        .unwrap()
        .expect("fast html batch commit");
        assert_eq!(
            fast.bytes,
            b"<div><a href='/1'>ONE</a><b id='x'>TWO</b></div>"
        );

        // move_node returns LayoutConflict cleanly for HTML.
        assert_eq!(
            s.move_node(
                EditTarget::Path(&[EditStep::Key("div"), EditStep::Key("a")]),
                EditTarget::Path(&[EditStep::Key("div")]),
                Position::Last,
            ),
            Err(EditError::LayoutConflict)
        );

        // resolve() ChildId -> EditTarget::Node(cid) matches project_tape() provenance.
        let mut s2 = EditSession::parse(b"<div><a>1</a><b>2</b></div>", FormatId::Html).unwrap();
        let a_resolved = s2
            .resolve(EditTarget::Path(&[
                EditStep::Key("div"),
                EditStep::Key("a"),
            ]))
            .unwrap();
        let (tape, _, prov) = s2.project_tape().unwrap();
        let a_prov = tape
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(idx, n)| {
                (n.kind() == Some(crate::model::NodeKind::Element)
                    && tape.raw_bytes(tape.nodes()[idx + 1]) == Some(b"a"))
                .then_some(prov[idx])
            })
            .unwrap();
        assert_eq!(a_prov, TapeProvenance::Direct(a_resolved));

        // Position::Before / Position::After using TapeProvenance::Direct(cid).
        let ins_id = s2
            .insert(
                EditTarget::Path(&[EditStep::Key("div")]),
                Position::After(a_resolved),
                InsertSpec::Member {
                    key: String::from("span"),
                    value: ValueSpec::String(String::from("mid")),
                },
            )
            .unwrap();
        let ins_cid = ChildId::node(ins_id).unwrap();
        s2.set(
            EditTarget::Node(ins_cid),
            ValueSpec::String(String::from("MID")),
        )
        .unwrap();
        assert_eq!(
            s2.commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap()
            .bytes,
            b"<div><a>1</a><span>MID</span><b>2</b></div>"
        );
        // Deleting via returned NodeId removes the newly inserted element cleanly.
        s2.delete(EditTarget::Node(ins_cid)).unwrap();
        // Deleting resolved source ChildId removes <a> cleanly.
        s2.delete(EditTarget::Node(a_resolved)).unwrap();
        assert_eq!(
            s2.commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap()
            .bytes,
            b"<div><b>2</b></div>"
        );
    }

    #[test]
    fn html_insert_array_preserves_order_and_rolls_back_bad_script_child() {
        let html = b"<ul><li>old</li></ul>";
        let mut s = EditSession::parse(html, FormatId::Html).unwrap();
        s.insert(
            EditTarget::Path(&[EditStep::Key("ul")]),
            Position::First,
            InsertSpec::Member {
                key: String::from("li"),
                value: ValueSpec::Array(vec![
                    ValueSpec::String(String::from("a")),
                    ValueSpec::String(String::from("b")),
                ]),
            },
        )
        .unwrap();
        assert_eq!(
            s.commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap()
            .bytes,
            b"<ul><li>a</li><li>b</li><li>old</li></ul>"
        );

        let mut s_at =
            EditSession::parse(b"<ul><li>x</li><li>y</li></ul>", FormatId::Html).unwrap();
        s_at.insert(
            EditTarget::Path(&[EditStep::Key("ul")]),
            Position::At(1),
            InsertSpec::Member {
                key: String::from("li"),
                value: ValueSpec::Array(vec![
                    ValueSpec::String(String::from("1")),
                    ValueSpec::String(String::from("2")),
                ]),
            },
        )
        .unwrap();
        assert_eq!(
            s_at.commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap()
            .bytes,
            b"<ul><li>x</li><li>1</li><li>2</li><li>y</li></ul>"
        );

        // Object insertion with unsafe </script> child rolls back cleanly.
        let base = b"<div><p>keep</p></div>";
        let mut s_bad = EditSession::parse(base, FormatId::Html).unwrap();
        assert!(
            s_bad
                .insert(
                    EditTarget::Path(&[EditStep::Key("div")]),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("section"),
                        value: ValueSpec::Object(vec![(
                            String::from("script"),
                            ValueSpec::String(String::from("</script>")),
                        )]),
                    },
                )
                .is_err()
        );
        assert_eq!(s_bad.commit(EditOptions::default()).unwrap().bytes, base);

        // Nested array insertion at `Position::At(1)` preserves document order.
        let mut s_nested =
            EditSession::parse(b"<ul><li>x</li><li>y</li></ul>", FormatId::Html).unwrap();
        s_nested
            .insert(
                EditTarget::Path(&[EditStep::Key("ul")]),
                Position::At(1),
                InsertSpec::Member {
                    key: String::from("li"),
                    value: ValueSpec::Array(vec![
                        ValueSpec::Array(vec![
                            ValueSpec::String(String::from("a")),
                            ValueSpec::String(String::from("b")),
                        ]),
                        ValueSpec::String(String::from("c")),
                    ]),
                },
            )
            .unwrap();
        assert_eq!(
            s_nested
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
            b"<ul><li>x</li><li>a</li><li>b</li><li>c</li><li>y</li></ul>"
        );

        // Position::After and Position::Before preserve array order.
        let mut s_after =
            EditSession::parse(b"<ul><li>x</li><li>y</li></ul>", FormatId::Html).unwrap();
        let x_id = s_after
            .resolve(EditTarget::Path(&[EditStep::Key("ul"), EditStep::Index(0)]))
            .unwrap();
        s_after
            .insert(
                EditTarget::Path(&[EditStep::Key("ul")]),
                Position::After(x_id),
                InsertSpec::Member {
                    key: String::from("li"),
                    value: ValueSpec::Array(vec![
                        ValueSpec::String(String::from("1")),
                        ValueSpec::String(String::from("2")),
                    ]),
                },
            )
            .unwrap();
        assert_eq!(
            s_after
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
            b"<ul><li>x</li><li>1</li><li>2</li><li>y</li></ul>"
        );

        let mut s_before =
            EditSession::parse(b"<ul><li>x</li><li>y</li></ul>", FormatId::Html).unwrap();
        let y_id = s_before
            .resolve(EditTarget::Path(&[EditStep::Key("ul"), EditStep::Index(1)]))
            .unwrap();
        s_before
            .insert(
                EditTarget::Path(&[EditStep::Key("ul")]),
                Position::Before(y_id),
                InsertSpec::Member {
                    key: String::from("li"),
                    value: ValueSpec::Array(vec![
                        ValueSpec::String(String::from("1")),
                        ValueSpec::String(String::from("2")),
                    ]),
                },
            )
            .unwrap();
        assert_eq!(
            s_before
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
            b"<ul><li>x</li><li>1</li><li>2</li><li>y</li></ul>"
        );
    }

    #[test]
    fn html_canonical_decimals_on_attr_text_and_item_insert() {
        let mut s = EditSession::parse(b"<p a=\"0\">old</p>", FormatId::Html).unwrap();
        s.set(
            EditTarget::Path(&[EditStep::Key("p"), EditStep::Attr("a")]),
            ValueSpec::Raw(String::from("123456789012345678901234567890.50")),
        )
        .unwrap();
        assert!(matches!(
            s.set(
                EditTarget::Path(&[EditStep::Key("p"), EditStep::Attr("a")]),
                ValueSpec::Raw(String::from("<bad>")),
            ),
            Err(EditError::UnspellableValue)
        ));
        s.set(
            EditTarget::Path(&[EditStep::Key("p"), EditStep::Key("#text")]),
            ValueSpec::Raw(String::from("-99.2500")),
        )
        .unwrap();
        s.insert(
            EditTarget::Path(&[EditStep::Key("p")]),
            Position::Last,
            InsertSpec::Item(ValueSpec::Raw(String::from("42.0"))),
        )
        .unwrap();
        s.insert(
            EditTarget::Path(&[EditStep::Key("p")]),
            Position::Last,
            InsertSpec::Item(ValueSpec::Raw(String::from("<b>hi</b>"))),
        )
        .unwrap();
        assert_eq!(
            s.commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap()
            .bytes,
            b"<p a=\"123456789012345678901234567890.50\">-99.250042.0<b>hi</b></p>"
        );
    }

    #[test]
    fn html_insert_depth_limit_accounts_for_parent_depth_and_rolls_back() {
        use crate::formats::html::DEFAULT_HTML_MAX_DEPTH;
        use crate::model::cst::CstLimitError;

        fn nested_div_spec(levels: usize) -> ValueSpec {
            let mut cur = ValueSpec::String(String::from("leaf"));
            for _ in 0..levels {
                cur = ValueSpec::Object(vec![(String::from("div"), cur)]);
            }
            cur
        }

        // 1. Deeply nested object inserted under `<html><body>` exceeding DEFAULT_HTML_MAX_DEPTH
        //    must fail with `DepthExceeded` and leave the document completely unchanged & valid.
        let base = b"<html><body><p>keep</p></body></html>";
        let mut s = EditSession::parse(base, FormatId::Html).unwrap();
        let err = s
            .insert(
                EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("body")]),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("div"),
                    value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 2),
                },
            )
            .unwrap_err();
        assert_eq!(err, EditError::Limit(CstLimitError::DepthExceeded));
        let committed = s
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(committed.bytes, base);

        // 2. Existing parent depth is counted: a shallow insert (15 levels) inside a 500-deep
        //    element exceeds DEFAULT_HTML_MAX_DEPTH (512) and rolls back cleanly.
        let existing_divs = 498;
        let mut deep_html = String::from("<html><body>");
        for _ in 0..existing_divs {
            deep_html.push_str("<div>");
        }
        deep_html.push_str("<p>ok</p>");
        for _ in 0..existing_divs {
            deep_html.push_str("</div>");
        }
        deep_html.push_str("</body></html>");

        let mut path = Vec::with_capacity(existing_divs + 2);
        path.push(EditStep::Key("html"));
        path.push(EditStep::Key("body"));
        for _ in 0..existing_divs {
            path.push(EditStep::Key("div"));
        }

        let mut s_deep = EditSession::parse(deep_html.as_bytes(), FormatId::Html).unwrap();
        // Existing depth is 2 + 498 = 500; inserting 13 nested divs reaches 513 > 512.
        let err_deep = s_deep
            .insert(
                EditTarget::Path(&path),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("div"),
                    value: nested_div_spec(12),
                },
            )
            .unwrap_err();
        assert_eq!(err_deep, EditError::Limit(CstLimitError::DepthExceeded));
        assert_eq!(
            s_deep
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
            deep_html.as_bytes()
        );

        // Inserting 12 nested divs reaches exact depth 512 and commits cleanly with `verify: true`.
        s_deep
            .insert(
                EditTarget::Path(&path),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("div"),
                    value: nested_div_spec(11),
                },
            )
            .unwrap();
        let ok = s_deep
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert!(core::str::from_utf8(&ok.bytes).unwrap().contains("leaf"));

        // 3. Deeply nested `ValueSpec::Array` wrappers are also bounded iteratively.
        let mut arr = ValueSpec::String(String::from("x"));
        for _ in 0..=DEFAULT_HTML_MAX_DEPTH {
            arr = ValueSpec::Array(vec![arr]);
        }
        let mut s_arr = EditSession::parse(base, FormatId::Html).unwrap();
        assert_eq!(
            s_arr
                .insert(
                    EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("body")]),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("span"),
                        value: arr,
                    },
                )
                .unwrap_err(),
            EditError::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(
            s_arr
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
            base
        );

        // At `elem_depth == DEFAULT_HTML_MAX_DEPTH`, empty arrays still report `EmptyMarkupArray`
        // while non-empty arrays fail fast with `DepthExceeded` without rolling out elements.
        let wrap_to_max_depth = |leaf: ValueSpec| {
            let mut cur = leaf;
            for _ in 0..(DEFAULT_HTML_MAX_DEPTH - 2) {
                cur = ValueSpec::Object(vec![(String::from("div"), cur)]);
            }
            cur
        };
        let mut s_empty_arr = EditSession::parse(base, FormatId::Html).unwrap();
        assert_eq!(
            s_empty_arr
                .insert(
                    EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("body")]),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("div"),
                        value: wrap_to_max_depth(ValueSpec::Array(Vec::new())),
                    },
                )
                .unwrap_err(),
            EditError::EmptyMarkupArray
        );
        let mut s_nonempty_arr = EditSession::parse(base, FormatId::Html).unwrap();
        assert_eq!(
            s_nonempty_arr
                .insert(
                    EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("body")]),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("div"),
                        value: wrap_to_max_depth(ValueSpec::Array(vec![
                            ValueSpec::String(String::from("a")),
                            ValueSpec::String(String::from("b")),
                        ])),
                    },
                )
                .unwrap_err(),
            EditError::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(
            s_nonempty_arr
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
            base
        );

        // 4. Bare HTML fragment `<div><p>ok</p></div>` accounts for implicit `<html>`/`<body>`
        //    wrappers (+2 -> effective depth 3 for `<div>`): inserting 510 nested divs (effective
        //    depth 513) rejects and rolls back; inserting 509 (exact depth 512) verifies cleanly.
        let frag = b"<div><p>ok</p></div>";
        let mut s_frag = EditSession::parse(frag, FormatId::Html).unwrap();
        let err_frag = s_frag
            .insert(
                EditTarget::Path(&[EditStep::Key("div")]),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("div"),
                    value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 3),
                },
            )
            .unwrap_err();
        assert_eq!(err_frag, EditError::Limit(CstLimitError::DepthExceeded));
        assert_eq!(
            s_frag
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
            frag
        );
        s_frag
            .insert(
                EditTarget::Path(&[EditStep::Key("div")]),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("div"),
                    value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 4),
                },
            )
            .unwrap();
        let ok_frag = s_frag
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert!(
            core::str::from_utf8(&ok_frag.bytes)
                .unwrap()
                .contains("leaf")
        );

        // Also check partial-wrapper fragments: `<body>` (+1 implicit `html`),
        // `<html><div>` (+1 implicit `body`), and `<html><head>` (+0 implicit).
        for (doc, target_path, parent_eff_depth) in [
            (
                b"<body><p>ok</p></body>".as_slice(),
                &[EditStep::Key("body")][..],
                2usize,
            ),
            (
                b"<html><div><p>ok</p></div></html>".as_slice(),
                &[EditStep::Key("html"), EditStep::Key("div")][..],
                3usize,
            ),
        ] {
            let mut sess = EditSession::parse(doc, FormatId::Html).unwrap();
            assert_eq!(
                sess.insert(
                    EditTarget::Path(target_path),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("div"),
                        value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - parent_eff_depth),
                    },
                )
                .unwrap_err(),
                EditError::Limit(CstLimitError::DepthExceeded)
            );
            sess.insert(
                EditTarget::Path(target_path),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("div"),
                    value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - parent_eff_depth - 1),
                },
            )
            .unwrap();
            let committed_frag = sess
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap();
            assert!(
                core::str::from_utf8(&committed_frag.bytes)
                    .unwrap()
                    .contains("leaf")
            );
        }

        // `<html><head></head></html>` gets +0 implicit wrappers: inserting `<template>` +
        // nested divs under `<head>` reaches depth 512 cleanly and rejects at 513.
        let head_doc = b"<html><head></head></html>";
        let mut s_head = EditSession::parse(head_doc, FormatId::Html).unwrap();
        assert_eq!(
            s_head
                .insert(
                    EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("head")]),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("template"),
                        value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 2),
                    },
                )
                .unwrap_err(),
            EditError::Limit(CstLimitError::DepthExceeded)
        );
        s_head
            .insert(
                EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("head")]),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("template"),
                    value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 3),
                },
            )
            .unwrap();
        let ok_head = s_head
            .commit(EditOptions {
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert!(
            core::str::from_utf8(&ok_head.bytes)
                .unwrap()
                .contains("leaf")
        );

        // 5. WHATWG implicit `<tbody>`/`<tr>` wrappers:
        //    - `<table><tr><td></td></tr></table>` -> `html/body/table/tbody/tr/td` (effective depth 6)
        //    - `<table><td></td></table>` -> `html/body/table/tbody/tr/td` (effective depth 6)
        for (doc, target_path, parent_eff_depth) in [
            (
                b"<table><tr><td></td></tr></table>".as_slice(),
                &[
                    EditStep::Key("table"),
                    EditStep::Key("tr"),
                    EditStep::Key("td"),
                ][..],
                6usize,
            ),
            (
                b"<table><td></td></table>".as_slice(),
                &[EditStep::Key("table"), EditStep::Key("td")][..],
                6usize,
            ),
            (
                b"<TABLE><TBODY><TD></TD></TBODY></TABLE>".as_slice(),
                &[
                    EditStep::Key("table"),
                    EditStep::Key("tbody"),
                    EditStep::Key("td"),
                ][..],
                6usize,
            ),
        ] {
            let mut sess = EditSession::parse(doc, FormatId::Html).unwrap();
            assert_eq!(
                sess.insert(
                    EditTarget::Path(target_path),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("div"),
                        value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - parent_eff_depth),
                    },
                )
                .unwrap_err(),
                EditError::Limit(CstLimitError::DepthExceeded)
            );
            assert_eq!(
                sess.commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
                doc
            );
            sess.insert(
                EditTarget::Path(target_path),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("div"),
                    value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - parent_eff_depth - 1),
                },
            )
            .unwrap();
            let committed_tbl = sess
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap();
            assert!(
                core::str::from_utf8(&committed_tbl.bytes)
                    .unwrap()
                    .contains("leaf")
            );
        }

        // Inserting `<table><tr><td>...</td></tr></table>`, `<table><td>...</td></table>`, and
        // `<table><tbody><th>...</th></tbody></table>` subtrees under `<html><body>`, plus
        // inserting `<td>` directly under `<table>` / `<tbody>`.
        let empty_body = b"<html><body></body></html>";
        for build_spec in [
            |levels: usize| {
                (
                    "table",
                    ValueSpec::Object(vec![(
                        String::from("tr"),
                        ValueSpec::Object(vec![(String::from("td"), nested_div_spec(levels))]),
                    )]),
                )
            },
            |levels: usize| {
                (
                    "table",
                    ValueSpec::Object(vec![(String::from("td"), nested_div_spec(levels))]),
                )
            },
            |levels: usize| {
                (
                    "TABLE",
                    ValueSpec::Object(vec![(
                        String::from("TBODY"),
                        ValueSpec::Object(vec![(String::from("TH"), nested_div_spec(levels))]),
                    )]),
                )
            },
        ] {
            let mut sess = EditSession::parse(empty_body, FormatId::Html).unwrap();
            let (key, too_deep) = build_spec(DEFAULT_HTML_MAX_DEPTH - 5);
            assert_eq!(
                sess.insert(
                    EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("body")]),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from(key),
                        value: too_deep,
                    },
                )
                .unwrap_err(),
                EditError::Limit(CstLimitError::DepthExceeded)
            );
            assert_eq!(
                sess.commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
                empty_body
            );
            let (key_ok, exact_ok) = build_spec(DEFAULT_HTML_MAX_DEPTH - 6);
            sess.insert(
                EditTarget::Path(&[EditStep::Key("html"), EditStep::Key("body")]),
                Position::Last,
                InsertSpec::Member {
                    key: String::from(key_ok),
                    value: exact_ok,
                },
            )
            .unwrap();
            let committed_sub = sess
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap();
            assert!(
                core::str::from_utf8(&committed_sub.bytes)
                    .unwrap()
                    .contains("leaf")
            );
        }

        // Inserting `<td>` directly into `<table>` (+2 implicit `tbody`+`tr`) and `<tbody>` (+1 `tr`).
        for (doc, target_path) in [
            (b"<table></table>".as_slice(), &[EditStep::Key("table")][..]),
            (
                b"<table><tbody></tbody></table>".as_slice(),
                &[EditStep::Key("table"), EditStep::Key("tbody")][..],
            ),
        ] {
            let mut sess = EditSession::parse(doc, FormatId::Html).unwrap();
            assert_eq!(
                sess.insert(
                    EditTarget::Path(target_path),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from("td"),
                        value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 5),
                    },
                )
                .unwrap_err(),
                EditError::Limit(CstLimitError::DepthExceeded)
            );
            assert_eq!(
                sess.commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
                doc
            );
            sess.insert(
                EditTarget::Path(target_path),
                Position::Last,
                InsertSpec::Member {
                    key: String::from("td"),
                    value: nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 6),
                },
            )
            .unwrap();
            let committed_cell = sess
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap();
            assert!(
                core::str::from_utf8(&committed_cell.bytes)
                    .unwrap()
                    .contains("leaf")
            );
        }

        // 6. Direct `DOCUMENT` (`EditTarget::Path(&[])`) insertions for `"html"` (section child),
        //    `"body"`, `"div"`, and `"html"` with a non-section child (`inserted_is_root_html` + `extra`).
        let empty_doc = b"";
        for (key, too_deep, exact_ok) in [
            (
                "html",
                ValueSpec::Object(vec![(
                    String::from("body"),
                    nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 1),
                )]),
                ValueSpec::Object(vec![(
                    String::from("body"),
                    nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 2),
                )]),
            ),
            (
                "body",
                nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 1),
                nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 2),
            ),
            (
                "div",
                nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 2),
                nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 3),
            ),
            (
                "html",
                ValueSpec::Object(vec![(
                    String::from("div"),
                    nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 2),
                )]),
                ValueSpec::Object(vec![(
                    String::from("div"),
                    nested_div_spec(DEFAULT_HTML_MAX_DEPTH - 3),
                )]),
            ),
        ] {
            let mut sess = EditSession::parse(empty_doc, FormatId::Html).unwrap();
            assert_eq!(
                sess.insert(
                    EditTarget::Path(&[]),
                    Position::Last,
                    InsertSpec::Member {
                        key: String::from(key),
                        value: too_deep,
                    },
                )
                .unwrap_err(),
                EditError::Limit(CstLimitError::DepthExceeded)
            );
            assert_eq!(
                sess.commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap()
                .bytes,
                empty_doc
            );
            sess.insert(
                EditTarget::Path(&[]),
                Position::Last,
                InsertSpec::Member {
                    key: String::from(key),
                    value: exact_ok,
                },
            )
            .unwrap();
            let committed_doc = sess
                .commit(EditOptions {
                    verify: true,
                    ..Default::default()
                })
                .unwrap();
            assert!(
                core::str::from_utf8(&committed_doc.bytes)
                    .unwrap()
                    .contains("leaf")
            );
        }
    }

    #[test]
    fn encode_html_id_checks_synth_tag_boundaries() {
        use super::html_bridge::{SYNTH_HTML_TAG, decode_html_id, encode_html_id};
        use crate::formats::html::edit::HtmlNodeId;
        use crate::model::cst::CstLimitError;

        let s = EditSession::parse(b"<div></div>", FormatId::Html).unwrap();

        let max_synth = HtmlNodeId(SYNTH_HTML_TAG - 1);
        let nid = encode_html_id(&s.tree, &[], max_synth).unwrap();
        let cid = ChildId::node(nid).unwrap();
        assert_eq!(
            decode_html_id(&s.tree, cid.as_node().unwrap()),
            Ok(max_synth)
        );

        assert_eq!(
            encode_html_id(&s.tree, &[], HtmlNodeId(SYNTH_HTML_TAG)),
            Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
        );
        assert_eq!(
            encode_html_id(&s.tree, &[], HtmlNodeId(1 << 31)),
            Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
        );
    }
}

#[cfg(all(test, feature = "__columnar"))]
mod columnar_tests {
    use alloc::boxed::Box;
    use alloc::string::String;
    use alloc::vec;

    use crate::model::columnar::{ScalarValue, TimeUnit};

    use super::ValueSpec;

    fn drop_deep_scalar(mut cur: ScalarValue) {
        loop {
            cur = match cur {
                ScalarValue::List(mut xs) if xs.len() == 1 => xs.pop().unwrap(),
                ScalarValue::Struct(mut fs) if fs.len() == 1 => fs.pop().unwrap().1,
                _ => break,
            };
        }
    }

    fn unwrap_nested_value_spec(mut cur: ValueSpec) -> (usize, ValueSpec) {
        let mut depth = 0usize;
        loop {
            cur = match cur {
                ValueSpec::Array(mut xs) if xs.len() == 1 => {
                    depth += 1;
                    xs.pop().unwrap()
                }
                ValueSpec::Object(mut fs) if fs.len() == 1 => {
                    depth += 1;
                    fs.pop().unwrap().1
                }
                other => return (depth, other),
            };
        }
    }

    #[test]
    fn value_spec_from_scalar_covers_types_nesting_and_depth_truncation() {
        assert_eq!(ValueSpec::from_scalar(&ScalarValue::Null), ValueSpec::Null);
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Absent),
            ValueSpec::Null
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Bool(true)),
            ValueSpec::Bool(true)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Int32(-12)),
            ValueSpec::Int(-12)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Int64(99)),
            ValueSpec::Int(99)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Float64(1.25)),
            ValueSpec::Float(1.25)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Utf8(String::from("hi"))),
            ValueSpec::String(String::from("hi"))
        );

        // UInt64: i64-fitting vs u64::MAX raw decimal fallback.
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::UInt64(42)),
            ValueSpec::Int(42)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::UInt64(u64::MAX)),
            ValueSpec::Raw(String::from("18446744073709551615"))
        );

        // Int128: i64-fitting vs i128::MIN / i128::MAX raw decimal fallback.
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Int128(-7)),
            ValueSpec::Int(-7)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Int128(i128::MIN)),
            ValueSpec::Raw(String::from("-170141183460469231731687303715884105728"))
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Int128(i128::MAX)),
            ValueSpec::Raw(String::from("170141183460469231731687303715884105727"))
        );

        // Decimal128: positive, zero, and negative scale.
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Decimal128 {
                value: 12_345,
                precision: 10,
                scale: 2,
            }),
            ValueSpec::Raw(String::from("123.45"))
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Decimal128 {
                value: -5,
                precision: 10,
                scale: 3,
            }),
            ValueSpec::Raw(String::from("-0.005"))
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Decimal128 {
                value: 42,
                precision: 10,
                scale: -3,
            }),
            ValueSpec::Raw(String::from("42000"))
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Decimal128 {
                value: -7,
                precision: 10,
                scale: -2,
            }),
            ValueSpec::Raw(String::from("-700"))
        );

        // Date32 and Timestamp64.
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Date32(19_723)),
            ValueSpec::Int(19_723)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Date32(-5)),
            ValueSpec::Int(-5)
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Timestamp64 {
                ticks: 1_700_000_000_123,
                tz_id: 0,
                unit: TimeUnit::Millisecond,
            }),
            ValueSpec::Int(1_700_000_000_123)
        );

        // Binary and Variant lowercase hex encoding.
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Binary(vec![])),
            ValueSpec::String(String::from("0x"))
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Binary(vec![0x00, 0x0a, 0xde, 0xad, 0xff])),
            ValueSpec::String(String::from("0x000adeadff"))
        );
        assert_eq!(
            ValueSpec::from_scalar(&ScalarValue::Variant(vec![0x01, 0xbe, 0xef])),
            ValueSpec::String(String::from("0x01beef"))
        );

        // Nested List and Struct (including empty containers).
        let nested = ScalarValue::Struct(vec![
            (Box::from("empty_list"), ScalarValue::List(vec![])),
            (Box::from("empty_obj"), ScalarValue::Struct(vec![])),
            (
                Box::from("items"),
                ScalarValue::List(vec![
                    ScalarValue::Int64(1),
                    ScalarValue::Struct(vec![(
                        Box::from("raw"),
                        ScalarValue::Binary(vec![0xca, 0xfe]),
                    )]),
                ]),
            ),
        ]);
        assert_eq!(
            ValueSpec::from_scalar(&nested),
            ValueSpec::Object(vec![
                (String::from("empty_list"), ValueSpec::Array(vec![])),
                (String::from("empty_obj"), ValueSpec::Object(vec![])),
                (
                    String::from("items"),
                    ValueSpec::Array(vec![
                        ValueSpec::Int(1),
                        ValueSpec::Object(vec![(
                            String::from("raw"),
                            ValueSpec::String(String::from("0xcafe")),
                        )]),
                    ]),
                ),
            ])
        );

        // Depth boundary: 1023 wrappers preserve inner leaf; > 1024 truncates to Null at depth 1024.
        let mut ok_list = ScalarValue::Int64(42);
        for _ in 0..1023 {
            ok_list = ScalarValue::List(vec![ok_list]);
        }
        let (ok_depth, ok_leaf) = unwrap_nested_value_spec(ValueSpec::from_scalar(&ok_list));
        assert_eq!(ok_depth, 1023);
        assert_eq!(ok_leaf, ValueSpec::Int(42));
        drop_deep_scalar(ok_list);

        let mut deep_list = ScalarValue::Int64(42);
        for _ in 0..1026 {
            deep_list = ScalarValue::List(vec![deep_list]);
        }
        let (list_depth, list_leaf) = unwrap_nested_value_spec(ValueSpec::from_scalar(&deep_list));
        assert_eq!(list_depth, 1024);
        assert_eq!(list_leaf, ValueSpec::Null);
        drop_deep_scalar(deep_list);

        let mut deep_struct = ScalarValue::Int64(42);
        for _ in 0..1026 {
            deep_struct = ScalarValue::Struct(vec![(Box::from("k"), deep_struct)]);
        }
        let (struct_depth, struct_leaf) =
            unwrap_nested_value_spec(ValueSpec::from_scalar(&deep_struct));
        assert_eq!(struct_depth, 1024);
        assert_eq!(struct_leaf, ValueSpec::Null);
        drop_deep_scalar(deep_struct);
    }
}
