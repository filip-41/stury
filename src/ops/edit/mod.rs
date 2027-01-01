//! Unified format-aware byte-preserving document editing session ([`EditSession`]).

#![forbid(unsafe_code)]

#[cfg(feature = "fmt-json")]
pub(crate) mod fast_json;
#[cfg(feature = "fmt-html")]
mod html_bridge;
#[cfg(feature = "fmt-markdown")]
mod markdown_bridge;
/// Unified target resolution for paths, direct CST nodes, and tape provenance handles.
#[doc(hidden)]
pub mod path;
/// Post-commit round-trip, edit-application, and tape-equivalence verifier.
#[doc(hidden)]
pub mod verify;

#[cfg(feature = "fmt-html")]
use html_bridge::{
    html_commit_session, html_delete_fact_target, html_delete_target, html_insert_target,
    html_rename_target, html_reorder_target, html_replace_raw_target, html_resolve_child_id,
    html_set_fact_target, html_set_target, map_html_edit_err,
};
#[cfg(feature = "fmt-markdown")]
use markdown_bridge::{
    md_delete_fact_path, md_delete_path, md_flush_inner_fm, md_insert_path, md_rename_path,
    md_replace_raw_path, md_resolve_path, md_set_fact_path, md_set_path,
};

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
pub use path::{
    EditStep, EditTarget, OwnedStep, as_edit_steps, parse_json_pointer, with_owned_pointer_retry,
    with_pointer_retry,
};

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
        use crate::ops::{TreeStep, map_tree_iter};
        const MAX_DEPTH: usize = 1024;
        map_tree_iter(
            v,
            0,
            Some(MAX_DEPTH),
            || Ok::<_, core::convert::Infallible>(ValueSpec::Null),
            |cur| {
                Ok(match cur {
                    SV::Null | SV::Absent => TreeStep::Scalar(ValueSpec::Null),
                    SV::Bool(b) => TreeStep::Scalar(ValueSpec::Bool(*b)),
                    SV::Int32(i) => TreeStep::Scalar(ValueSpec::Int(i64::from(*i))),
                    SV::Int64(i) => TreeStep::Scalar(ValueSpec::Int(*i)),
                    SV::UInt64(u) => TreeStep::Scalar(
                        i64::try_from(*u)
                            .map(ValueSpec::Int)
                            .unwrap_or_else(|_| ValueSpec::Raw(alloc::format!("{u}"))),
                    ),
                    SV::Int128(i) => TreeStep::Scalar(
                        i64::try_from(*i)
                            .map(ValueSpec::Int)
                            .unwrap_or_else(|_| ValueSpec::Raw(alloc::format!("{i}"))),
                    ),
                    SV::Decimal128 { value, scale, .. } => {
                        let mut s = String::new();
                        crate::model::write::format_decimal128(*value, *scale, &mut s);
                        TreeStep::Scalar(ValueSpec::Raw(s))
                    }
                    SV::Date32(d) => TreeStep::Scalar(ValueSpec::Int(i64::from(*d))),
                    SV::Timestamp64 { ticks, .. } => TreeStep::Scalar(ValueSpec::Int(*ticks)),
                    SV::Float64(f) => TreeStep::Scalar(ValueSpec::Float(*f)),
                    SV::Utf8(s) => TreeStep::Scalar(ValueSpec::String(s.clone())),
                    SV::Binary(b) | SV::Variant(b) => {
                        const HEX: &[u8; 16] = b"0123456789abcdef";
                        let mut s = String::with_capacity(2 + b.len() * 2);
                        s.push_str("0x");
                        for &byte in b {
                            s.push(HEX[(byte >> 4) as usize] as char);
                            s.push(HEX[(byte & 15) as usize] as char);
                        }
                        TreeStep::Scalar(ValueSpec::String(s))
                    }
                    SV::List(xs) => TreeStep::Arr(xs),
                    SV::Struct(fs) => TreeStep::Obj(fs),
                })
            },
            |k| String::from(k.as_ref()),
            ValueSpec::Array,
            ValueSpec::Object,
            || ValueSpec::Null,
        )
        .unwrap_or_else(|e| match e {})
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
    (@html $self:ident, $target:ident, [$($arg:ident),*], $html_fn:ident) => {
        #[cfg(feature = "fmt-html")]
        if let Some(ref mut hs) = $self.html {
            return $html_fn(hs, &$self.tree, $target $(, $arg)*);
        }
    };
    (@html $self:ident, $target:ident, [$($arg:ident),*]) => {};
    (@md $self:ident, $target:ident, [$($arg:ident),*], $md_fn:ident) => {
        #[cfg(feature = "fmt-markdown")]
        if $self.format == FormatId::Markdown
            && let EditTarget::Path(steps) = $target
        {
            return $md_fn($self, steps $(, $arg)*);
        }
    };
    (@md $self:ident, $target:ident, [$($arg:ident),*]) => {};
    ($(
        $(#[$meta:meta])*
        pub fn $name:ident(&mut self, $target:ident: EditTarget<'_> $(, $arg:ident: $ty:ty)*) -> Result<$ret:ty, EditError> {
            $(html: $html_fn:ident,)?
            $(md: $md_fn:ident,)?
            kind: $kind:expr
        }
    )*) => {
        $(
            $(#[$meta])*
            pub fn $name(&mut self, $target: EditTarget<'_> $(, $arg: $ty)*) -> Result<$ret, EditError> {
                delegate_edit_ops!(@html self, $target, [$($arg),*] $(, $html_fn)?);
                delegate_edit_ops!(@md self, $target, [$($arg),*] $(, $md_fn)?);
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

    fn resolve_inner(
        &mut self,
        target: EditTarget<'_>,
        for_edit: bool,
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
        if !for_edit {
            let driver = self.driver.ok_or(EditError::InvalidTarget)?;
            return path::resolve_target_with_driver(
                &mut self.tree,
                driver,
                target,
                path::ResolveMode::Read,
            );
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

    /// Resolves `target` to a live CST [`ChildId`].
    pub fn resolve(&mut self, target: EditTarget<'_>) -> Result<ChildId, EditError> {
        self.resolve_inner(target, false)
    }

    /// Resolves `target` for a mutating edit, unsharing YAML aliases/merge keys when
    /// `edit_anchors` is enabled (or returning [`EditError::AliasUnshare`] otherwise).
    pub(crate) fn resolve_for_edit(
        &mut self,
        target: EditTarget<'_>,
    ) -> Result<ChildId, EditError> {
        self.resolve_inner(target, true)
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

    fn project_tape_inner(
        &self,
        all_keys: bool,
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
        if all_keys {
            driver.project_tape_all_keys(&self.tree)
        } else {
            driver.project_tape(&self.tree)
        }
    }

    /// Projects a [`TreeTape`], optional [`TreeFacts`], and [`TapeProvenance`] map from the live CST.
    pub fn project_tape(
        &self,
    ) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        self.project_tape_inner(false)
    }

    /// Projects a [`TreeTape`], optional [`TreeFacts`], and [`TapeProvenance`] map from the live
    /// CST while retaining all duplicate keys (for formats that otherwise deduplicate on projection).
    pub fn project_tape_all_keys(
        &self,
    ) -> Result<(TreeTape<'_>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        self.project_tape_inner(true)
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

    delegate_edit_ops! {
        /// Replaces the value at `target` with `value`, preserving surrounding whitespace and comments.
        pub fn set(&mut self, target: EditTarget<'_>, value: ValueSpec) -> Result<(), EditError> {
            html: html_set_target,
            md: md_set_path,
            kind: MutationKind::ValueReplace
        }
        /// Inserts a new member or item into `container` at `pos`, inheriting style and spacing.
        pub fn insert(&mut self, container: EditTarget<'_>, pos: Position, spec: InsertSpec) -> Result<NodeId, EditError> {
            html: html_insert_target,
            md: md_insert_path,
            kind: MutationKind::ContainerMutate
        }
        /// Renames an object member key in place, inheriting its quote / unquoted identifier style.
        pub fn rename(&mut self, target: EditTarget<'_>, new_key: &str) -> Result<(), EditError> {
            html: html_rename_target,
            md: md_rename_path,
            kind: MutationKind::RenameKey
        }
        /// Replaces the value at `target` with a validated raw syntax fragment.
        pub fn replace_raw(&mut self, target: EditTarget<'_>, raw: &str) -> Result<(), EditError> {
            html: html_replace_raw_target,
            md: md_replace_raw_path,
            kind: MutationKind::ValueReplace
        }
        /// Sets a comment or format metadata fact on `target`.
        pub fn set_fact(&mut self, target: EditTarget<'_>, fact: FactEdit) -> Result<(), EditError> {
            html: html_set_fact_target,
            md: md_set_fact_path,
            kind: MutationKind::FactMutate {
                is_yaml_anchor: matches!(fact, FactEdit::YamlAnchor(_)),
            }
        }
        /// Removes comments or format metadata from the selected fact zone on `target`.
        pub fn delete_fact(&mut self, target: EditTarget<'_>, selector: FactSelector) -> Result<(), EditError> {
            html: html_delete_fact_target,
            md: md_delete_fact_path,
            kind: MutationKind::FactMutate {
                is_yaml_anchor: matches!(selector, FactSelector::YamlAnchor),
            }
        }
        /// Reorders direct members/items of `container` according to the permutation `new_order`.
        pub fn reorder(&mut self, container: EditTarget<'_>, new_order: &[usize]) -> Result<(), EditError> {
            html: html_reorder_target,
            kind: MutationKind::ContainerMutate
        }
        /// Formats a flow container subtree into pretty-printed multiline block layout.
        pub fn flow_to_block(&mut self, target: EditTarget<'_>, indent: usize, tab: bool) -> Result<(), EditError> {
            kind: MutationKind::LayoutConvert
        }
        /// Collapses a multiline container subtree into compact single-line flow layout.
        pub fn block_to_flow(&mut self, target: EditTarget<'_>) -> Result<(), EditError> {
            kind: MutationKind::LayoutConvert
        }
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
            return html_delete_target(hs, &self.tree, target);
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
        // When deleting by key path on formats that allow duplicate keys, also remove shadowed
        // earlier duplicates so the deleted key does not silently reappear with an older value.
        if let EditTarget::Path(steps) = target
            && matches!(steps.last(), Some(EditStep::Key(_)))
            && matches!(
                self.format,
                FormatId::Json
                    | FormatId::Jsonc
                    | FormatId::Json5
                    | FormatId::Yaml
                    | FormatId::Dotenv
                    | FormatId::Ini
                    | FormatId::Properties
                    | FormatId::Lua
                    | FormatId::Hcl
            )
        {
            loop {
                match self.mutate_target(target, MutationKind::DeleteEntry, |d, t, c| {
                    d.delete(t, c, policy)
                }) {
                    Ok(extra) => self.record_delete_outcome(extra, policy, record),
                    Err(EditError::NotFound) => break,
                    Err(e) => return Err(e),
                }
            }
        }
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

fn node_byte_span(tree: &CstTree, nid: NodeId) -> Option<(usize, usize)> {
    let (f, l) = (
        tree.first_token(nid).and_then(|t| tree.token(t))?,
        tree.last_token(nid).and_then(|t| tree.token(t))?,
    );
    if f.span.is_synth() || l.span.is_synth() {
        return None;
    }
    let (lo, hi) = (
        f.span.offset() as usize,
        (l.span.offset() as usize).saturating_add(l.span.len() as usize),
    );
    (lo <= hi && hi <= tree.source().len()).then_some((lo, hi))
}

fn splice_indented(src: &[u8], lo: usize, hi: usize, formatted: &[u8]) -> Vec<u8> {
    let body = formatted.strip_suffix(b"\n").unwrap_or(formatted);
    let ls = src[..lo]
        .iter()
        .rposition(|&b| b == b'\n')
        .map_or(0, |p| p + 1);
    let indent = &src[ls..ls
        + src[ls..lo]
            .iter()
            .take_while(|&&b| b == b' ' || b == b'\t')
            .count()];
    let mut out = Vec::with_capacity(src.len() + body.len());
    out.extend_from_slice(&src[..lo]);
    for (i, line) in body.split(|&b| b == b'\n').enumerate() {
        if i > 0 {
            out.push(b'\n');
            if !line.is_empty() {
                out.extend_from_slice(indent);
            }
        }
        out.extend_from_slice(line);
    }
    out.extend_from_slice(&src[hi..]);
    out
}

/// Formats the tightest CST subtree covering `start_byte..end_byte` in `bytes` (preserving
/// surrounding bytes verbatim and re-indenting continuation lines), falling back to formatting
/// the full document when the range covers the entire input, `format` lacks a CST, or the
/// narrowed slice cannot be formatted independently.
///
/// The caller provides `format_slice` (for example `|slice| stury::format(slice, format, &opts)`)
/// so Layer 9 remains decoupled from the top-level facade while supporting every writable format.
pub fn format_byte_range<E: From<EditError>>(
    bytes: &[u8],
    format: FormatId,
    start_byte: usize,
    end_byte: usize,
    mut format_slice: impl FnMut(&[u8]) -> Result<Vec<u8>, E>,
) -> Result<Vec<u8>, E> {
    if start_byte > end_byte || end_byte > bytes.len() {
        return Err(EditError::InvalidTarget.into());
    }
    let mut res = None;
    if !(start_byte == 0 && end_byte == bytes.len())
        && format
            .caps()
            .flags
            .contains(crate::model::format::CapFlags::HAS_CST)
    {
        let session = EditSession::parse_encoded(bytes, None, format)?;
        let (tree, src) = (session.tree(), session.tree().source().as_bytes());
        let (mut best, mut stack) = (None::<(NodeId, usize, usize)>, vec![tree.root()]);
        while let Some(nid) = stack.pop() {
            if let Some((lo, hi)) = node_byte_span(tree, nid)
                && lo <= start_byte
                && end_byte <= hi
            {
                if tree.node(nid).map(|n| n.syntax_kind())
                    != Some(crate::model::cst::SyntaxKind::ROOT)
                    && best.is_none_or(|(_, blo, bhi)| hi - lo <= bhi - blo)
                {
                    best = Some((nid, lo, hi));
                }
                stack.extend(tree.children_of(nid).iter().filter_map(|c| c.as_node()));
            }
        }
        res = best.and_then(|(nid, lo, hi)| {
            let (slo, shi) = match tree.node(nid).map(|n| n.syntax_kind()) {
                Some(
                    crate::model::cst::SyntaxKind::MEMBER | crate::model::cst::SyntaxKind::ENTRY,
                ) => tree
                    .children_of(nid)
                    .iter()
                    .rev()
                    .find_map(|c| c.as_node().and_then(|id| node_byte_span(tree, id)))
                    .unwrap_or((lo, hi)),
                _ => (lo, hi),
            };
            format_slice(&src[slo..shi])
                .ok()
                .map(|f| splice_indented(src, slo, shi, &f))
        });
    }
    match res {
        Some(v) => Ok(v),
        None => format_slice(bytes),
    }
}

#[cfg(all(
    test,
    any(feature = "fmt-json", feature = "fmt-markdown", feature = "fmt-html")
))]
#[allow(dead_code)]
mod test_helpers {
    use super::*;
    pub(super) fn k(s: &str) -> EditStep<'_> {
        EditStep::Key(s)
    }
    pub(super) fn vs(s: &str) -> ValueSpec {
        ValueSpec::String(s.into())
    }
    pub(super) fn mem(key: &str, value: ValueSpec) -> InsertSpec {
        InsertSpec::Member {
            key: key.into(),
            value,
        }
    }
    pub(super) fn commit_v(s: &mut EditSession) -> CommitResult {
        s.commit(EditOptions {
            verify: true,
            ..Default::default()
        })
        .expect("commit")
    }
    pub(super) fn commit_v_str(s: &mut EditSession) -> String {
        String::from_utf8(commit_v(s).bytes).unwrap()
    }
}

#[cfg(all(test, feature = "fmt-json"))]
mod tests {
    use super::test_helpers::{commit_v, k, mem};
    use super::*;

    #[test]
    fn edit_session_basic_roundtrip_and_strict_conversion() {
        let raw = b"{\n  \"a\": 1, // keep\n  \"b\": 'hi'\n}\n";
        let mut s = EditSession::parse(raw, FormatId::Json5).expect("parse");
        s.set(EditTarget::Path(&[k("a")]), ValueSpec::Int(42))
            .unwrap();
        s.insert(
            EditTarget::Path(&[]),
            Position::Last,
            mem(
                "c",
                ValueSpec::Array(vec![ValueSpec::Bool(true), ValueSpec::Null]),
            ),
        )
        .unwrap();
        let res = commit_v(&mut s);
        assert!(res.bytes.windows(16).any(|w| w == b"\"a\": 42, // keep"));
        let strict = s
            .commit(EditOptions {
                target_format: Some(FormatId::Json),
                verify: true,
                ..Default::default()
            })
            .unwrap();
        assert!(strict.dropped.contains(FactMask::COMMENT | FactMask::STYLE));
    }

    #[test]
    fn apply_batch_validates_overwritten_ops_and_deduplicates_index_deletes() {
        let raw = b"{\"a\": 1, \"arr\": [10, 20, 30, 40]}";
        let mut s = EditSession::parse(raw, FormatId::Json).unwrap();
        let pa = [k("a")];
        // Invalid overwritten ReplaceRaw and non-finite float must fail and roll back cleanly.
        for bad in [
            BatchEditOp::ReplaceRaw {
                path: &pa,
                raw: "{broken",
            },
            BatchEditOp::Set {
                path: &pa,
                value: ValueSpec::Float(f64::NAN),
            },
        ] {
            assert!(
                s.apply_batch(&[
                    bad,
                    BatchEditOp::Set {
                        path: &pa,
                        value: ValueSpec::Int(2)
                    }
                ])
                .is_err()
            );
        }
        assert_eq!(s.commit(EditOptions::default()).unwrap().bytes, raw);

        // Duplicate indexed deletes targeting the same element remove it once.
        let p_arr = [k("arr"), EditStep::Index(1)];
        s.apply_batch(&[
            BatchEditOp::Delete { path: &p_arr },
            BatchEditOp::Delete { path: &p_arr },
        ])
        .unwrap();
        assert_eq!(commit_v(&mut s).bytes, b"{\"a\": 1, \"arr\": [10, 30, 40]}");
    }

    #[test]
    fn set_path_autovivify_rolls_back_on_nan_value() {
        let raw = br#"{"existing": 1}"#;
        let mut s = EditSession::parse(raw, FormatId::Json).unwrap();
        assert!(
            s.set_path(&[k("new"), k("nested")], ValueSpec::Float(f64::NAN), true)
                .is_err()
        );
        assert_eq!(s.commit(EditOptions::default()).unwrap().bytes, raw);
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn yaml_edit_anchors_single_op_rollback_and_complex_key_verify() {
        let yaml = b"base: &a\n  x: 1\nref: *a\n";
        let mut s = EditSession::parse(yaml, FormatId::Yaml).unwrap();
        s.set_edit_anchors(true);
        assert!(
            crate::ops::diff::apply_patch_to_session(
                &mut s,
                &[crate::ops::diff::DiffOp::Replace {
                    path: "/ref/x".into(),
                    old_value: None,
                    value: crate::ops::diff::DiffValue::Bytes(vec![1, 2]),
                }],
            )
            .is_err()
        );
        assert_eq!(s.commit(EditOptions::default()).unwrap().bytes, yaml);

        // YAML complex container key passes post-commit verifier without false positive.
        let mut sc = EditSession::parse(b"? [a, b]\n: val\nother: 1\n", FormatId::Yaml).unwrap();
        sc.set(EditTarget::Path(&[k("other")]), ValueSpec::Int(2))
            .unwrap();
        assert!(
            core::str::from_utf8(&commit_v(&mut sc).bytes)
                .unwrap()
                .contains("other: 2")
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn failed_commit_preserves_pending_unshared_and_hoisted_detached() {
        let yaml = b"base: &a\n  x: 1\n# detached\n\ndrop_me: 0\n# detached\nref: *a\n";
        let mut s = EditSession::parse(yaml, FormatId::Yaml).unwrap();
        s.set_edit_anchors(true);
        s.delete(EditTarget::Path(&[k("drop_me")])).unwrap();
        s.set(EditTarget::Path(&[k("ref"), k("x")]), ValueSpec::Int(2))
            .unwrap();
        let assert_pending = |sess: &EditSession| {
            assert!(!sess.pending_unshared.is_empty() && !sess.hoisted_detached.is_empty());
        };
        assert_pending(&s);

        let del_opts = EditOptions {
            edit_anchors: true,
            comment_policy: CommentPolicy::DeleteAttached,
            ..Default::default()
        };
        assert!(
            s.commit(EditOptions {
                target_format: Some(FormatId::Csv),
                ..del_opts
            })
            .is_err()
        );
        assert_pending(&s);

        let mut s_preserve = s.clone();
        let preserved = s_preserve
            .commit(EditOptions {
                edit_anchors: true,
                comment_policy: CommentPolicy::PreserveDetached,
                verify: true,
                ..Default::default()
            })
            .unwrap();
        let p_out = core::str::from_utf8(&preserved.bytes).unwrap();
        assert!(
            !preserved.unshared.is_empty()
                && p_out.matches("# detached").count() == 2
                && p_out.contains("x: 2")
        );

        assert_eq!(
            s.commit(EditOptions {
                edit_anchors: false,
                ..del_opts
            }),
            Err(EditError::AliasUnshare)
        );
        assert_pending(&s);

        let res = s
            .commit(EditOptions {
                verify: true,
                ..del_opts
            })
            .unwrap();
        let out = core::str::from_utf8(&res.bytes).unwrap();
        assert!(
            !res.unshared.is_empty()
                && out.matches("# detached").count() == 1
                && out.contains("# detached\nref:")
                && out.contains("x: 2")
                && s.pending_unshared.is_empty()
                && s.hoisted_detached.is_empty(),
            "{out}"
        );

        let flow = b"{a: 1, b: 2}\n";
        let mut s_reflow = EditSession::parse(flow, FormatId::Yaml).unwrap();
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
        assert_eq!(s_reflow.commit(EditOptions::default()).unwrap().bytes, flow);
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn resolve_tape_path_ignores_non_string_yaml_scalar_keys() {
        let s = EditSession::parse(b"null: 1\ntrue: 3\n\"\": 2\n", FormatId::Yaml).unwrap();
        let (tape, _, _) = s.project_tape().unwrap();
        assert_eq!(tape.nodes()[1].kind(), Some(crate::model::NodeKind::Null));
        let idx = resolve_tape_path(&tape, &[k("")], true).unwrap();
        assert_eq!(
            tape.nodes()[idx].kind(),
            Some(crate::model::NodeKind::Number)
        );
        assert_eq!(tape.raw_bytes(tape.nodes()[idx]), Some(b"2".as_slice()));
    }
}

#[cfg(all(test, feature = "fmt-markdown"))]
mod markdown_tests {
    use super::test_helpers::{commit_v_str, k, mem, vs};
    use super::*;

    fn fm_path<'a>(tail: &[EditStep<'a>]) -> Vec<EditStep<'a>> {
        let mut p = Vec::with_capacity(tail.len() + 1);
        p.push(k("frontmatter"));
        p.extend_from_slice(tail);
        p
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn edit_session_markdown_yaml_frontmatter_preserves_comments_and_prose() {
        let md = "---\n# Header comment\ntitle: Original Title\ndraft: true\nmeta:\n  author: Ada\n  version: 1\ntags:\n  - rust\n  - markdown\n---\n\n# Untouched Heading\n\nEvery byte of *this* prose   stays  verbatim!\n";
        let mut s = EditSession::parse(md.as_bytes(), FormatId::Markdown).unwrap();
        s.set(
            EditTarget::Path(&fm_path(&[k("title")])),
            vs("Updated Title"),
        )
        .unwrap();
        s.set(
            EditTarget::Path(&fm_path(&[k("meta"), k("version")])),
            ValueSpec::Int(2),
        )
        .unwrap();
        s.set(
            EditTarget::Path(&fm_path(&[k("tags"), EditStep::Index(1)])),
            vs("cst"),
        )
        .unwrap();
        s.insert(
            EditTarget::Path(&fm_path(&[])),
            Position::Last,
            mem("published", ValueSpec::Bool(true)),
        )
        .unwrap();
        s.delete(EditTarget::Path(&fm_path(&[k("draft")]))).unwrap();
        let out = commit_v_str(&mut s);
        for needle in [
            "# Header comment\n",
            "title: Updated Title\n",
            "version: 2\n",
            "- cst\n",
            "published: true\n",
        ] {
            assert!(out.contains(needle), "missing {needle:?}:\n{out}");
        }
        assert!(
            !out.contains("draft:")
                && out.ends_with(
                    "\n# Untouched Heading\n\nEvery byte of *this* prose   stays  verbatim!\n"
                ),
            "{out}"
        );
    }

    #[cfg(feature = "fmt-config")]
    #[test]
    fn edit_session_markdown_toml_frontmatter_edit_insert_delete() {
        let md = "+++\n# TOML comment\ntitle = \"Old\"\ndraft = true\n+++\n\n# Body\n\nKeep this prose byte-for-byte.\n";
        let mut s = EditSession::parse(md.as_bytes(), FormatId::Markdown).unwrap();
        s.set(EditTarget::Path(&fm_path(&[k("title")])), vs("New"))
            .unwrap();
        s.insert(
            EditTarget::Path(&fm_path(&[])),
            Position::Last,
            mem("weight", ValueSpec::Int(10)),
        )
        .unwrap();
        s.delete(EditTarget::Path(&fm_path(&[k("draft")]))).unwrap();
        let out = commit_v_str(&mut s);
        assert!(
            out.contains("# TOML comment\n")
                && out.contains("title = \"New\"")
                && out.contains("weight = 10")
                && !out.contains("draft")
                && out.ends_with("\n+++\n\n# Body\n\nKeep this prose byte-for-byte.\n"),
            "{out}"
        );
    }

    #[test]
    fn edit_session_markdown_batch_rollback_patch_and_merge() {
        let base = "---\ntitle: Guide\n---\n\n# Overview\n\nSee [Docs](https://old.example) for info.\n\n- [ ] Task A\n- [ ] Task B\n\n| Item | State |\n| --- | --- |\n| Core | Todo |\n\n## Notes\n\nUntouched prose with  extra  spaces.\n";
        let v_opts = EditOptions {
            verify: true,
            ..Default::default()
        };

        // 1. Transaction / apply_batch rollback leaves zero edits.
        let mut s = EditSession::parse(base.as_bytes(), FormatId::Markdown).unwrap();
        assert!(
            s.apply_batch(&[
                BatchEditOp::Set {
                    path: &[k("tasks"), EditStep::Index(0)],
                    value: ValueSpec::Bool(true)
                },
                BatchEditOp::Set {
                    path: &[k("sections"), k("nonexistent")],
                    value: vs("nope")
                },
            ])
            .is_err()
        );
        let clean = s.commit(v_opts).unwrap();
        assert!(clean.bytes == base.as_bytes() && clean.edits.is_empty());

        // 2. RFC 6902 patch across frontmatter, table, task, link, and section.
        #[cfg(not(feature = "fmt-yaml"))]
        assert_eq!(
            s.set(EditTarget::Path(&fm_path(&[k("title")])), vs("Guide v2")),
            Err(EditError::InvalidTarget)
        );
        let rep = |path: &str, value| crate::ops::diff::DiffOp::Replace {
            path: path.into(),
            old_value: None,
            value,
        };
        let ops = vec![
            #[cfg(feature = "fmt-yaml")]
            rep(
                "/frontmatter/title",
                crate::ops::diff::DiffValue::String("Guide v2".into()),
            ),
            rep(
                "/links/0/href",
                crate::ops::diff::DiffValue::String("https://new.example".into()),
            ),
            rep("/tasks/1", crate::ops::diff::DiffValue::Bool(true)),
            rep(
                "/tables/0/rows/0/State",
                crate::ops::diff::DiffValue::String("Done".into()),
            ),
        ];
        let patched =
            crate::ops::diff::apply_patch_cst(base.as_bytes(), FormatId::Markdown, &ops, v_opts)
                .unwrap();
        let ps = core::str::from_utf8(&patched.bytes).unwrap();
        #[cfg(feature = "fmt-yaml")]
        assert!(ps.contains("title: Guide v2\n"), "{ps}");
        assert!(
            ps.contains("See [Docs](https://new.example) for info.")
                && ps.contains("- [ ] Task A\n- [x] Task B\n")
                && ps.contains("| Core | Done |\n")
                && ps.ends_with("## Notes\n\nUntouched prose with  extra  spaces.\n"),
            "{ps}"
        );

        // 3. 3-way guarded lossless CST merge combining non-conflicting ours + theirs edits.
        let ours = base.replace("| Core | Todo |", "| Core | Shipped |");
        let theirs = base
            .replace("https://old.example", "https://merged.example")
            .replace("- [ ] Task B", "- [x] Task B");
        let crate::ops::diff::MergeResult::Clean(merged_bytes) = crate::ops::diff::merge_cst(
            base.as_bytes(),
            ours.as_bytes(),
            theirs.as_bytes(),
            FormatId::Markdown,
            &crate::ops::diff::MergeOptions {
                edit_options: v_opts,
                ..Default::default()
            },
        )
        .unwrap() else {
            panic!("expected Clean merge");
        };
        let ms = core::str::from_utf8(&merged_bytes).unwrap();
        assert!(
            ms.contains("| Core | Shipped |")
                && ms.contains("https://merged.example")
                && ms.contains("- [ ] Task A\n- [x] Task B\n")
                && ms.ends_with("## Notes\n\nUntouched prose with  extra  spaces.\n"),
            "{ms}"
        );
    }

    #[cfg(feature = "fmt-yaml")]
    #[test]
    fn edit_session_markdown_comment_only_fm_crlf_creation_yaml11_and_cached_batch() {
        let doc = "---\n# Keep this header comment\ndraft: true\n---\n\n# Body\n\nProse.\n";
        let mut s = EditSession::parse(doc.as_bytes(), FormatId::Markdown).unwrap();
        let (fm_root, fm_title) = (fm_path(&[]), fm_path(&[k("title")]));
        s.set(
            EditTarget::Path(&fm_path(&[k("#text")])),
            vs("# Keep this header comment\n"),
        )
        .unwrap();
        assert!(s.resolve(EditTarget::Path(&fm_title)).is_err());
        s.insert(
            EditTarget::Path(&fm_root),
            Position::Last,
            mem("title", vs("Hello")),
        )
        .unwrap();
        assert!(s.resolve(EditTarget::Path(&fm_title)).is_ok());
        assert!(!s.project_tape().unwrap().0.nodes().is_empty());
        s.insert(
            EditTarget::Path(&fm_root),
            Position::Last,
            mem("confirm", vs("yes")),
        )
        .unwrap();
        assert!(
            s.transaction::<EditError>(|tx| {
                tx.set(EditTarget::Path(&fm_title), vs("Rolled Back"))?;
                Err(EditError::NotFound)
            })
            .is_err()
        );
        let out = commit_v_str(&mut s);
        assert!(
            out.contains("# Keep this header comment\n")
                && out.contains("title: Hello\n")
                && !out.contains("Rolled Back")
                && (out.contains("confirm: \"yes\"\n") || out.contains("confirm: 'yes'\n"))
                && out.ends_with("\n---\n\n# Body\n\nProse.\n"),
            "{out}"
        );

        let mut s_crlf =
            EditSession::parse(b"# Title\r\n\r\nBody prose.\r\n", FormatId::Markdown).unwrap();
        s_crlf
            .insert(
                EditTarget::Path(&[]),
                Position::First,
                mem(
                    "frontmatter",
                    ValueSpec::Object(vec![
                        ("title".into(), vs("Doc")),
                        ("flag".into(), vs("yes")),
                    ]),
                ),
            )
            .unwrap();
        let out_crlf = commit_v_str(&mut s_crlf);
        assert!(
            out_crlf.starts_with("---\r\n")
                && out_crlf.contains("title: Doc\r\n")
                && (out_crlf.contains("flag: \"yes\"\r\n") || out_crlf.contains("flag: 'yes'\r\n"))
                && out_crlf.ends_with("---\r\n\r\n# Title\r\n\r\nBody prose.\r\n")
                && !out_crlf
                    .as_bytes()
                    .iter()
                    .enumerate()
                    .any(|(i, &b)| b == b'\n' && (i == 0 || out_crlf.as_bytes()[i - 1] != b'\r')),
            "{out_crlf:?}"
        );
    }
}

#[cfg(all(test, feature = "fmt-html"))]
mod html_tests {
    use super::test_helpers::{commit_v, commit_v_str, k, mem, vs};
    use super::*;

    fn parse_html(src: &[u8]) -> EditSession {
        EditSession::parse(src, FormatId::Html).unwrap()
    }
    fn nested_div_spec(levels: usize) -> ValueSpec {
        (0..levels).fold(vs("leaf"), |cur, _| {
            ValueSpec::Object(vec![("div".into(), cur)])
        })
    }
    fn assert_depth_boundary(
        doc: &[u8],
        path: &[EditStep<'_>],
        key: &str,
        too_deep: ValueSpec,
        exact_ok: ValueSpec,
    ) {
        use crate::model::cst::CstLimitError;
        let mut sess = parse_html(doc);
        assert_eq!(
            sess.insert(EditTarget::Path(path), Position::Last, mem(key, too_deep))
                .unwrap_err(),
            EditError::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(commit_v(&mut sess).bytes, doc);
        sess.insert(EditTarget::Path(path), Position::Last, mem(key, exact_ok))
            .unwrap();
        assert!(commit_v_str(&mut sess).contains("leaf"));
    }

    #[test]
    fn edit_session_html_lossless_attrs_text_delete_and_insert() {
        let html = "<!DOCTYPE html>\n<html>\n<body>\n  <!-- keep -->\n  <ul>\n    <li>one\n    <li>two\n  </ul>\n  <a class=\"ad\" href='/old'>Buy</a>\n  <script>if (a < b) {}</script>\n</body>\n</html>\n";
        let a_path = [k("html"), k("body"), k("a")];
        let mut s = parse_html(html.as_bytes());
        s.set(
            EditTarget::Path(&[a_path[0], a_path[1], a_path[2], EditStep::Attr("href")]),
            vs("/sale"),
        )
        .unwrap();
        s.set_fact(
            EditTarget::Path(&a_path),
            FactEdit::XmlAttr {
                name: "rel".into(),
                value: "noopener".into(),
            },
        )
        .unwrap();
        s.delete(EditTarget::Path(&[
            a_path[0],
            a_path[1],
            a_path[2],
            k("@class"),
        ]))
        .unwrap();
        s.set(EditTarget::Path(&a_path), vs("Shop & Save")).unwrap();
        assert_eq!(
            commit_v_str(&mut s),
            html.replace(
                "<a class=\"ad\" href='/old'>Buy</a>",
                "<a href='/sale' rel=\"noopener\">Shop &amp; Save</a>"
            )
        );
    }

    #[test]
    fn edit_session_html_delete_unclosed_li_and_insert_child() {
        let mut s = parse_html(b"<ul><li>one<li>two<li>three</ul>");
        s.delete(EditTarget::Path(&[k("ul"), k("li"), EditStep::Index(1)]))
            .unwrap();
        s.insert(
            EditTarget::Path(&[k("ul")]),
            Position::Last,
            mem("li", vs("four")),
        )
        .unwrap();
        assert_eq!(
            commit_v_str(&mut s),
            "<ul><li>one<li>three<li>four</li></ul>"
        );
    }

    #[test]
    fn edit_session_html_transaction_rollback_and_fast_commit() {
        let html = b"<div id='x'><a href='/old'>hi</a><script>var a = 1;</script></div>";
        let mut s = parse_html(html);
        assert!(
            s.apply_batch(&[
                BatchEditOp::Set {
                    path: &[k("div"), k("a"), k("@href")],
                    value: vs("/new")
                },
                BatchEditOp::Set {
                    path: &[k("div"), k("script")],
                    value: vs("</script>")
                },
            ])
            .is_err()
        );
        assert_eq!(s.commit(EditOptions::default()).unwrap().bytes, html);

        let fast = EditSession::try_fast_html_commit(
            html,
            &[BatchEditOp::Set {
                path: &[k("div"), k("a"), k("@href")],
                value: vs("/sale"),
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
        let mut s = parse_html(b"<main><a href='/old'>go</a></main>");
        let target_attr = [k("main"), k("a"), EditStep::Attr("target")];
        assert_eq!(
            s.set(EditTarget::Path(&target_attr), vs("_blank")),
            Err(EditError::NotFound)
        );
        s.set_path(&target_attr, vs("_blank"), false).unwrap();
        s.delete_fact(
            EditTarget::Path(&[k("main"), k("a")]),
            FactSelector::XmlAttr("href".into()),
        )
        .unwrap();
        assert_eq!(
            commit_v_str(&mut s),
            r#"<main><a target="_blank">go</a></main>"#
        );
    }

    #[test]
    fn edit_session_html_provenance_reorder_and_layout_errors() {
        let mut s = parse_html(b"<ul>\n  <li>a</li>\n  <li>b</li>\n  <li>c</li>\n</ul>");
        let ul = [k("ul")];
        let (tape, _, prov) = s.project_tape().unwrap();
        assert!(prov.len() == tape.nodes().len() && !prov.is_empty());
        assert_eq!(
            s.flow_to_block(EditTarget::Path(&ul), 2, false),
            Err(EditError::LayoutConflict)
        );
        assert_eq!(
            s.block_to_flow(EditTarget::Path(&ul)),
            Err(EditError::LayoutConflict)
        );

        s.reorder(EditTarget::Path(&ul), &[2, 0, 1]).unwrap();
        assert_eq!(
            commit_v_str(&mut s),
            "<ul>\n  <li>c</li>\n  <li>a</li>\n  <li>b</li>\n</ul>"
        );
        s.set(
            EditTarget::Path(&[k("ul"), k("li"), EditStep::Index(0)]),
            vs("C!"),
        )
        .unwrap();
        s.reorder(EditTarget::Path(&ul), &[1, 0, 2]).unwrap();
        assert_eq!(
            commit_v_str(&mut s),
            "<ul>\n  <li>a</li>\n  <li>C!</li>\n  <li>b</li>\n</ul>"
        );

        let mut s_del = parse_html(b"<ul><li>1</li><li>2</li><li>3</li></ul>");
        s_del
            .delete(EditTarget::Path(&[k("ul"), k("li"), EditStep::Index(1)]))
            .unwrap();
        s_del.reorder(EditTarget::Path(&ul), &[1, 0]).unwrap();
        assert_eq!(commit_v_str(&mut s_del), "<ul><li>3</li><li>1</li></ul>");

        let frag = parse_html(b"<div><a>1</a><b>2</b></div>");
        let (ftape, _, fprov) = frag.project_tape().unwrap();
        let elem_tags: Vec<_> = ftape
            .nodes()
            .iter()
            .enumerate()
            .filter_map(|(idx, n)| {
                (n.kind() == Some(crate::model::NodeKind::Element)).then(|| {
                    let tag = ftape
                        .raw_bytes(ftape.nodes()[idx + 1])
                        .and_then(|b| core::str::from_utf8(b).ok())
                        .unwrap_or("");
                    matches!(tag, "div" | "a" | "b").then(|| {
                        let TapeProvenance::Direct(cid) = fprov[idx] else {
                            panic!("expected Direct provenance");
                        };
                        (tag, cid.as_node().unwrap())
                    })
                })?
            })
            .collect();
        assert!(
            elem_tags.len() == 3
                && elem_tags[0].1 != elem_tags[1].1
                && elem_tags[1].1 != elem_tags[2].1
        );

        let mut frag_t = parse_html(b"<div><a>1</a>tail</div>");
        let (tt, _, tp) = frag_t.project_tape().unwrap();
        let (mut div_cid, mut a_cid, mut tail_cid) = (None, None, None);
        for (idx, n) in tt.nodes().iter().enumerate() {
            let TapeProvenance::Direct(cid) = tp[idx] else {
                continue;
            };
            match n.kind() {
                Some(crate::model::NodeKind::Element) => {
                    match tt.raw_bytes(tt.nodes()[idx + 1]).unwrap_or(b"") {
                        b"div" => div_cid = Some(cid),
                        b"a" => a_cid = Some(cid),
                        _ => {}
                    }
                }
                Some(crate::model::NodeKind::Text) if tt.raw_bytes(*n) == Some(b"tail") => {
                    tail_cid = Some(cid)
                }
                _ => {}
            }
        }
        assert!(tail_cid == div_cid && tail_cid != a_cid);
        let a_target = EditTarget::Node(a_cid.unwrap());
        frag_t.set(a_target, vs("ONE")).unwrap();
        assert_eq!(commit_v(&mut frag_t).bytes, b"<div><a>ONE</a>tail</div>");
        frag_t.delete(a_target).unwrap();
        assert_eq!(commit_v(&mut frag_t).bytes, b"<div>tail</div>");
    }

    #[test]
    fn html_unified_api_edit_patch_merge_and_cst_driver() {
        let flags = FormatId::Html.caps().flags;
        assert!(flags.contains(
            crate::model::format::CapFlags::HAS_CST
                | crate::model::format::CapFlags::WRITE_SORT_KEYS
        ));

        let mut s = crate::edit(b"<div id='x'><p>hello</p></div>", FormatId::Html).unwrap();
        s.set(EditTarget::Path(&[k("div"), k("p")]), vs("world"))
            .unwrap();
        assert_eq!(
            s.commit(EditOptions::default()).unwrap().bytes,
            b"<div id='x'><p>world</p></div>"
        );

        let base = b"<html><body><div><a>1</a><b>2</b></div></body></html>";
        assert_eq!(
            crate::merge(
                base,
                b"<html><body><div><a>10</a><b>2</b></div></body></html>",
                b"<html><body><div><a>1</a><b>20</b></div></body></html>",
                FormatId::Html,
                &crate::MergeOptions::default(),
            )
            .unwrap(),
            crate::MergeResult::Clean(
                b"<html><body><div><a>10</a><b>20</b></div></body></html>".to_vec()
            )
        );
        let patched = crate::patch(
            base,
            FormatId::Html,
            &[crate::DiffOp::Replace {
                path: "/html/body/div/a".into(),
                old_value: None,
                value: crate::DiffValue::String("99".into()),
            }],
            EditOptions::default(),
        )
        .unwrap();
        assert_eq!(
            patched.bytes,
            b"<html><body><div><a>99</a><b>2</b></div></body></html>"
        );
    }

    #[test]
    fn html_batch_consecutive_sets_id_roundtrip_and_move_node_guard() {
        let html = b"<div><a href='/1'>one</a><b id='x'>two</b></div>";
        let want = b"<div><a href='/1'>ONE</a><b id='x'>TWO</b></div>";
        let ops = [
            BatchEditOp::Set {
                path: &[k("div"), k("a")],
                value: vs("ONE"),
            },
            BatchEditOp::Set {
                path: &[k("div"), k("b")],
                value: vs("TWO"),
            },
        ];
        let mut s = parse_html(html);
        s.apply_batch(&ops).unwrap();
        assert_eq!(commit_v(&mut s).bytes, want);
        assert_eq!(
            EditSession::try_fast_html_commit(
                html,
                &ops,
                EditOptions {
                    verify: true,
                    ..Default::default()
                }
            )
            .unwrap()
            .unwrap()
            .bytes,
            want
        );
        assert_eq!(
            s.move_node(
                EditTarget::Path(&[k("div"), k("a")]),
                EditTarget::Path(&[k("div")]),
                Position::Last
            ),
            Err(EditError::LayoutConflict)
        );

        let mut s2 = parse_html(b"<div><a>1</a><b>2</b></div>");
        let a_resolved = s2.resolve(EditTarget::Path(&[k("div"), k("a")])).unwrap();
        let (tape, _, prov) = s2.project_tape().unwrap();
        let a_prov = tape
            .nodes()
            .iter()
            .enumerate()
            .find_map(|(i, n)| {
                (n.kind() == Some(crate::model::NodeKind::Element)
                    && tape.raw_bytes(tape.nodes()[i + 1]) == Some(b"a"))
                .then_some(prov[i])
            })
            .unwrap();
        assert_eq!(a_prov, TapeProvenance::Direct(a_resolved));

        let ins_cid = ChildId::node(
            s2.insert(
                EditTarget::Path(&[k("div")]),
                Position::After(a_resolved),
                mem("span", vs("mid")),
            )
            .unwrap(),
        )
        .unwrap();
        s2.set(EditTarget::Node(ins_cid), vs("MID")).unwrap();
        assert_eq!(
            commit_v(&mut s2).bytes,
            b"<div><a>1</a><span>MID</span><b>2</b></div>"
        );
        s2.delete(EditTarget::Node(ins_cid)).unwrap();
        s2.delete(EditTarget::Node(a_resolved)).unwrap();
        assert_eq!(commit_v(&mut s2).bytes, b"<div><b>2</b></div>");
    }

    #[test]
    fn html_insert_array_preserves_order_and_rolls_back_bad_script_child() {
        let pair = |a: &str, b: &str| ValueSpec::Array(vec![vs(a), vs(b)]);
        let nested = ValueSpec::Array(vec![pair("a", "b"), vs("c")]);
        for (doc, kind, val, want) in [
            (
                b"<ul><li>old</li></ul>".as_slice(),
                0u8,
                pair("a", "b"),
                b"<ul><li>a</li><li>b</li><li>old</li></ul>".as_slice(),
            ),
            (
                b"<ul><li>x</li><li>y</li></ul>",
                1,
                pair("1", "2"),
                b"<ul><li>x</li><li>1</li><li>2</li><li>y</li></ul>",
            ),
            (
                b"<ul><li>x</li><li>y</li></ul>",
                1,
                nested,
                b"<ul><li>x</li><li>a</li><li>b</li><li>c</li><li>y</li></ul>",
            ),
            (
                b"<ul><li>x</li><li>y</li></ul>",
                2,
                pair("1", "2"),
                b"<ul><li>x</li><li>1</li><li>2</li><li>y</li></ul>",
            ),
            (
                b"<ul><li>x</li><li>y</li></ul>",
                3,
                pair("1", "2"),
                b"<ul><li>x</li><li>1</li><li>2</li><li>y</li></ul>",
            ),
        ] {
            let mut s = parse_html(doc);
            let pos = match kind {
                0 => Position::First,
                1 => Position::At(1),
                2 => Position::After(
                    s.resolve(EditTarget::Path(&[k("ul"), EditStep::Index(0)]))
                        .unwrap(),
                ),
                _ => Position::Before(
                    s.resolve(EditTarget::Path(&[k("ul"), EditStep::Index(1)]))
                        .unwrap(),
                ),
            };
            s.insert(EditTarget::Path(&[k("ul")]), pos, mem("li", val))
                .unwrap();
            assert_eq!(commit_v(&mut s).bytes, want);
        }

        let base = b"<div><p>keep</p></div>";
        let mut s_bad = parse_html(base);
        assert!(
            s_bad
                .insert(
                    EditTarget::Path(&[k("div")]),
                    Position::Last,
                    mem(
                        "section",
                        ValueSpec::Object(vec![("script".into(), vs("</script>"))])
                    )
                )
                .is_err()
        );
        assert_eq!(s_bad.commit(EditOptions::default()).unwrap().bytes, base);
    }

    #[test]
    fn html_canonical_decimals_on_attr_text_and_item_insert() {
        let mut s = parse_html(b"<p a=\"0\">old</p>");
        s.set(
            EditTarget::Path(&[k("p"), EditStep::Attr("a")]),
            ValueSpec::Raw("123456789012345678901234567890.50".into()),
        )
        .unwrap();
        assert!(matches!(
            s.set(
                EditTarget::Path(&[k("p"), EditStep::Attr("a")]),
                ValueSpec::Raw("<bad>".into())
            ),
            Err(EditError::UnspellableValue)
        ));
        s.set(
            EditTarget::Path(&[k("p"), k("#text")]),
            ValueSpec::Raw("-99.2500".into()),
        )
        .unwrap();
        for raw in ["42.0", "<b>hi</b>"] {
            s.insert(
                EditTarget::Path(&[k("p")]),
                Position::Last,
                InsertSpec::Item(ValueSpec::Raw(raw.into())),
            )
            .unwrap();
        }
        assert_eq!(
            commit_v(&mut s).bytes,
            b"<p a=\"123456789012345678901234567890.50\">-99.250042.0<b>hi</b></p>"
        );
    }

    #[test]
    fn html_insert_depth_limit_accounts_for_parent_depth_and_rolls_back() {
        use crate::formats::html::DEFAULT_HTML_MAX_DEPTH as MAX_D;
        use crate::model::cst::CstLimitError;

        let base = b"<html><body><p>keep</p></body></html>";
        let body_path = [k("html"), k("body")];
        let mut s = parse_html(base);
        assert_eq!(
            s.insert(
                EditTarget::Path(&body_path),
                Position::Last,
                mem("div", nested_div_spec(MAX_D - 2))
            )
            .unwrap_err(),
            EditError::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(commit_v(&mut s).bytes, base);

        let existing_divs = 498;
        let deep_html = alloc::format!(
            "<html><body>{}<p>ok</p>{}</body></html>",
            "<div>".repeat(existing_divs),
            "</div>".repeat(existing_divs)
        );
        let mut path = Vec::with_capacity(existing_divs + 2);
        path.extend_from_slice(&body_path);
        path.resize(existing_divs + 2, k("div"));
        assert_depth_boundary(
            deep_html.as_bytes(),
            &path,
            "div",
            nested_div_spec(12),
            nested_div_spec(11),
        );

        let arr = (0..=MAX_D).fold(vs("x"), |a, _| ValueSpec::Array(vec![a]));
        let mut s_arr = parse_html(base);
        assert_eq!(
            s_arr
                .insert(
                    EditTarget::Path(&body_path),
                    Position::Last,
                    mem("span", arr)
                )
                .unwrap_err(),
            EditError::Limit(CstLimitError::DepthExceeded)
        );
        assert_eq!(commit_v(&mut s_arr).bytes, base);

        let wrap_to_max =
            |leaf| (0..(MAX_D - 2)).fold(leaf, |c, _| ValueSpec::Object(vec![("div".into(), c)]));
        for (leaf, want_err) in [
            (ValueSpec::Array(Vec::new()), EditError::EmptyMarkupArray),
            (
                ValueSpec::Array(vec![vs("a"), vs("b")]),
                EditError::Limit(CstLimitError::DepthExceeded),
            ),
        ] {
            let mut sess = parse_html(base);
            assert_eq!(
                sess.insert(
                    EditTarget::Path(&body_path),
                    Position::Last,
                    mem("div", wrap_to_max(leaf))
                )
                .unwrap_err(),
                want_err
            );
            assert_eq!(commit_v(&mut sess).bytes, base);
        }

        let depth_cases: &[(&[u8], &[EditStep<'_>], &str, usize)] = &[
            (b"<div><p>ok</p></div>", &[k("div")], "div", 3),
            (b"<body><p>ok</p></body>", &[k("body")], "div", 2),
            (
                b"<html><div><p>ok</p></div></html>",
                &[k("html"), k("div")],
                "div",
                3,
            ),
            (
                b"<html><head></head></html>",
                &[k("html"), k("head")],
                "template",
                2,
            ),
            (
                b"<table><tr><td></td></tr></table>",
                &[k("table"), k("tr"), k("td")],
                "div",
                6,
            ),
            (
                b"<table><td></td></table>",
                &[k("table"), k("td")],
                "div",
                6,
            ),
            (
                b"<TABLE><TBODY><TD></TD></TBODY></TABLE>",
                &[k("table"), k("tbody"), k("td")],
                "div",
                6,
            ),
            (b"<table></table>", &[k("table")], "td", 5),
            (
                b"<table><tbody></tbody></table>",
                &[k("table"), k("tbody")],
                "td",
                5,
            ),
        ];
        for &(doc, target_path, key, eff_depth) in depth_cases {
            assert_depth_boundary(
                doc,
                target_path,
                key,
                nested_div_spec(MAX_D - eff_depth),
                nested_div_spec(MAX_D - eff_depth - 1),
            );
        }

        let empty_body = b"<html><body></body></html>";
        fn obj(k: &str, v: ValueSpec) -> ValueSpec {
            ValueSpec::Object(vec![(k.into(), v)])
        }
        for (key, build_spec) in [
            (
                "table",
                (|l| obj("tr", obj("td", nested_div_spec(l)))) as fn(usize) -> ValueSpec,
            ),
            (
                "table",
                (|l| obj("td", nested_div_spec(l))) as fn(usize) -> ValueSpec,
            ),
            (
                "TABLE",
                (|l| obj("TBODY", obj("TH", nested_div_spec(l)))) as fn(usize) -> ValueSpec,
            ),
        ] {
            assert_depth_boundary(
                empty_body,
                &body_path,
                key,
                build_spec(MAX_D - 5),
                build_spec(MAX_D - 6),
            );
        }

        for (key, too_deep, exact_ok) in [
            (
                "html",
                obj("body", nested_div_spec(MAX_D - 1)),
                obj("body", nested_div_spec(MAX_D - 2)),
            ),
            (
                "body",
                nested_div_spec(MAX_D - 1),
                nested_div_spec(MAX_D - 2),
            ),
            (
                "div",
                nested_div_spec(MAX_D - 2),
                nested_div_spec(MAX_D - 3),
            ),
            (
                "html",
                obj("div", nested_div_spec(MAX_D - 2)),
                obj("div", nested_div_spec(MAX_D - 3)),
            ),
        ] {
            assert_depth_boundary(b"", &[], key, too_deep, exact_ok);
        }
    }

    #[test]
    fn encode_html_id_checks_synth_tag_boundaries() {
        use super::html_bridge::{SYNTH_HTML_TAG, decode_html_id, encode_html_id};
        use crate::formats::html::edit::HtmlNodeId;
        use crate::model::cst::CstLimitError;

        let s = parse_html(b"<div></div>");
        let max_synth = HtmlNodeId(SYNTH_HTML_TAG - 1);
        let cid = ChildId::node(encode_html_id(&s.tree, &[], max_synth).unwrap()).unwrap();
        assert_eq!(
            decode_html_id(&s.tree, cid.as_node().unwrap()),
            Ok(max_synth)
        );
        for bad in [SYNTH_HTML_TAG, 1 << 31] {
            assert_eq!(
                encode_html_id(&s.tree, &[], HtmlNodeId(bad)),
                Err(EditError::Limit(CstLimitError::NodeLimitExceeded))
            );
        }
    }
}

#[cfg(all(test, feature = "__columnar"))]
mod columnar_tests {
    use alloc::boxed::Box;
    use alloc::vec;

    use super::ValueSpec;
    use crate::model::columnar::{ScalarValue, TimeUnit};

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
        for (sc, want) in [
            (ScalarValue::Null, ValueSpec::Null),
            (ScalarValue::Absent, ValueSpec::Null),
            (ScalarValue::Bool(true), ValueSpec::Bool(true)),
            (ScalarValue::Int32(-12), ValueSpec::Int(-12)),
            (ScalarValue::Int64(99), ValueSpec::Int(99)),
            (ScalarValue::Float64(1.25), ValueSpec::Float(1.25)),
            (
                ScalarValue::Utf8("hi".into()),
                ValueSpec::String("hi".into()),
            ),
            (ScalarValue::UInt64(42), ValueSpec::Int(42)),
            (
                ScalarValue::UInt64(u64::MAX),
                ValueSpec::Raw("18446744073709551615".into()),
            ),
            (ScalarValue::Int128(-7), ValueSpec::Int(-7)),
            (
                ScalarValue::Int128(i128::MIN),
                ValueSpec::Raw("-170141183460469231731687303715884105728".into()),
            ),
            (
                ScalarValue::Int128(i128::MAX),
                ValueSpec::Raw("170141183460469231731687303715884105727".into()),
            ),
            (
                ScalarValue::Decimal128 {
                    value: 12_345,
                    precision: 10,
                    scale: 2,
                },
                ValueSpec::Raw("123.45".into()),
            ),
            (
                ScalarValue::Decimal128 {
                    value: -5,
                    precision: 10,
                    scale: 3,
                },
                ValueSpec::Raw("-0.005".into()),
            ),
            (
                ScalarValue::Decimal128 {
                    value: 42,
                    precision: 10,
                    scale: -3,
                },
                ValueSpec::Raw("42000".into()),
            ),
            (
                ScalarValue::Decimal128 {
                    value: -7,
                    precision: 10,
                    scale: -2,
                },
                ValueSpec::Raw("-700".into()),
            ),
            (ScalarValue::Date32(19_723), ValueSpec::Int(19_723)),
            (ScalarValue::Date32(-5), ValueSpec::Int(-5)),
            (
                ScalarValue::Timestamp64 {
                    ticks: 1_700_000_000_123,
                    tz_id: 0,
                    unit: TimeUnit::Millisecond,
                },
                ValueSpec::Int(1_700_000_000_123),
            ),
            (ScalarValue::Binary(vec![]), ValueSpec::String("0x".into())),
            (
                ScalarValue::Binary(vec![0x00, 0x0a, 0xde, 0xad, 0xff]),
                ValueSpec::String("0x000adeadff".into()),
            ),
            (
                ScalarValue::Variant(vec![0x01, 0xbe, 0xef]),
                ValueSpec::String("0x01beef".into()),
            ),
        ] {
            assert_eq!(ValueSpec::from_scalar(&sc), want);
        }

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
                ("empty_list".into(), ValueSpec::Array(vec![])),
                ("empty_obj".into(), ValueSpec::Object(vec![])),
                (
                    "items".into(),
                    ValueSpec::Array(vec![
                        ValueSpec::Int(1),
                        ValueSpec::Object(vec![("raw".into(), ValueSpec::String("0xcafe".into()))]),
                    ])
                ),
            ])
        );

        let check_depth = |n: usize, is_struct: bool, want_depth: usize, want_leaf: ValueSpec| {
            let mut v = ScalarValue::Int64(42);
            for _ in 0..n {
                v = if is_struct {
                    ScalarValue::Struct(vec![(Box::from("k"), v)])
                } else {
                    ScalarValue::List(vec![v])
                };
            }
            assert_eq!(
                unwrap_nested_value_spec(ValueSpec::from_scalar(&v)),
                (want_depth, want_leaf)
            );
            drop_deep_scalar(v);
        };
        check_depth(1023, false, 1023, ValueSpec::Int(42));
        check_depth(1026, false, 1024, ValueSpec::Null);
        check_depth(1026, true, 1024, ValueSpec::Null);
    }
}
