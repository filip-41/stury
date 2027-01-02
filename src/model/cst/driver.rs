//! Format-neutral CST editing driver trait and shared edit specification types.

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;

use crate::model::TreeTape;
use crate::model::cst::FormatId;
use crate::model::cst::SyntaxKind;
use crate::model::cst::editor::TapeProvenance;
use crate::model::cst::layout::EditError;
use crate::model::cst::source::SourceBuf;
use crate::model::cst::tree::{ChildId, CstTree, NodeId, TokenId, TriviaPiece};
use crate::model::cst::trivia::CommentPolicy;
use crate::model::facts::TreeFacts;

/// Single navigation step inside an edit path (duplicate keys resolve to first match in document order).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum EditStep<'a> {
    /// Object or mapping member lookup by decoded UTF-8 key name.
    Key(&'a str),
    /// Ordered array or sequence element lookup by zero-based index.
    Index(usize),
    /// XML attribute lookup by attribute name.
    Attr(&'a str),
    /// XML namespace-qualified element lookup by expanded `(uri, local)` name.
    ExpandedName {
        /// Namespace URI (empty string for unnamespaced elements).
        uri: &'a str,
        /// Element local name.
        local: &'a str,
    },
}

/// Insertion position relative to an existing container's items.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Position {
    /// Before the first item in the container.
    First,
    /// After the last item in the container.
    Last,
    /// At logical item index `idx` (`0..=len`).
    At(usize),
    /// Immediately before the specified item/member CST child.
    Before(ChildId),
    /// Immediately after the specified item/member CST child.
    After(ChildId),
}

/// Logical value payload for value replacement and insertion operations.
#[derive(Debug, Clone, PartialEq)]
pub enum ValueSpec {
    /// `null` literal.
    Null,
    /// Boolean literal (`true` / `false`).
    Bool(bool),
    /// Signed 64-bit integer.
    Int(i64),
    /// IEEE-754 64-bit floating-point number.
    Float(f64),
    /// Logical UTF-8 string (quoted and escaped by the target format).
    String(String),
    /// Pre-formatted raw syntax fragment validated in the session's dialect.
    Raw(String),
    /// Ordered array of values.
    Array(Vec<ValueSpec>),
    /// Ordered list of `(key, value)` object members.
    Object(Vec<(String, ValueSpec)>),
}

impl ValueSpec {
    /// Returns `true` if this value is a primitive scalar (`Null`, `Bool`, `Int`, `Float`, or `String`).
    #[inline]
    #[must_use]
    pub const fn is_scalar(&self) -> bool {
        matches!(
            self,
            Self::Null | Self::Bool(_) | Self::Int(_) | Self::Float(_) | Self::String(_)
        )
    }
}

/// Element or member payload for container insertion.
#[derive(Debug, Clone, PartialEq)]
pub enum InsertSpec {
    /// Object/mapping key-value member.
    Member {
        /// Decoded UTF-8 key name.
        key: String,
        /// Member value.
        value: ValueSpec,
    },
    /// Array/sequence element value.
    Item(ValueSpec),
    /// Pre-formatted raw item/member syntax fragment.
    Raw(String),
}

/// Selects a comment or metadata fact zone on a target node.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum FactSelector {
    /// Leading comment block before an item or root value (Zone 2).
    HeadComment,
    /// Same-line trailing inline comment after an item (Zone 3).
    InlineComment,
    /// Footer comment inside a container before its closing delimiter (Zone 4).
    FooterComment,
    /// YAML type tag attached to a node (`!tag`, `!!str`, `!<uri>`).
    YamlTag,
    /// YAML anchor attached to a node (`&name`).
    YamlAnchor,
    /// XML attribute on an element identified by qualified name.
    XmlAttr(String),
    /// XML namespace declaration identified by prefix (`""` for default `xmlns`).
    XmlNs(String),
    /// XML processing instruction identified by target name.
    XmlPi(String),
}

impl FactSelector {
    /// Returns `true` for comment fact selectors (`HeadComment`, `InlineComment`, `FooterComment`).
    #[inline]
    #[allow(dead_code)]
    pub(crate) const fn is_comment(&self) -> bool {
        matches!(
            self,
            Self::HeadComment | Self::InlineComment | Self::FooterComment
        )
    }
}

/// Comment or metadata mutation payload for `set_fact`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FactEdit {
    /// Sets the leading head comment (Zone 2) on a target item or root value.
    HeadComment(String),
    /// Sets the same-line inline trailing comment (Zone 3) on a target item.
    InlineComment(String),
    /// Sets the container footer comment (Zone 4) before the closing delimiter.
    FooterComment(String),
    /// Sets or replaces the YAML tag (`!tag`, `!!str`, `!<uri>`) on a target node.
    YamlTag(String),
    /// Sets or replaces the YAML anchor (`&name` or `name`) on a target node.
    YamlAnchor(String),
    /// Sets or updates an XML attribute (`name="value"`) on an element.
    XmlAttr {
        /// Attribute qualified name (must not be `xmlns` or `xmlns:*`).
        name: String,
        /// Logical UTF-8 attribute value.
        value: String,
    },
    /// Sets or updates an XML namespace declaration (`xmlns="..."` or `xmlns:<prefix>="..."`).
    XmlNs {
        /// Namespace prefix (`""` for default `xmlns`).
        prefix: String,
        /// Namespace URI (`""` permitted only for default `xmlns=""`).
        uri: String,
    },
    /// Sets or updates an XML processing instruction (`<?target data?>`).
    XmlPi {
        /// Processing instruction target name.
        target: String,
        /// Processing instruction payload (empty emits `<?target?>`).
        data: String,
    },
}

impl FactEdit {
    /// Maps comment fact edits to their corresponding `(FactSelector, &str)`.
    #[inline]
    #[allow(dead_code)]
    pub(crate) fn as_comment_edit(&self) -> Option<(FactSelector, &str)> {
        match self {
            Self::HeadComment(s) => Some((FactSelector::HeadComment, s.as_str())),
            Self::InlineComment(s) => Some((FactSelector::InlineComment, s.as_str())),
            Self::FooterComment(s) => Some((FactSelector::FooterComment, s.as_str())),
            _ => None,
        }
    }
}

/// Records a YAML alias/anchor unsharing event performed during editing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnshareEvent {
    /// Name of the unshared anchor.
    pub anchor: String,
    /// Static reason explaining why the anchor was unshared.
    pub reason: &'static str,
}

/// Internal mutation classification passed to [`CstEditDriver::prepare_mutation`].
#[doc(hidden)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MutationKind {
    /// Replacing a scalar or container value.
    ValueReplace,
    /// Inserting, reordering, or moving inside a container.
    ContainerMutate,
    /// Deleting an entry or element.
    DeleteEntry,
    /// Renaming a member key.
    RenameKey,
    /// Mutating a comment or format metadata fact.
    FactMutate {
        /// True when mutating a YAML anchor fact.
        is_yaml_anchor: bool,
    },
    /// Converting between flow and block container layouts.
    LayoutConvert,
}

/// Comment pieces hoisted out of a deleted node for re-attachment.
#[doc(hidden)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HoistedComment {
    /// Owning CST node.
    pub owner: NodeId,
    /// Anchor token inside `owner`.
    pub token: TokenId,
    /// Hoisted trivia pieces.
    pub pieces: Vec<TriviaPiece>,
}

/// Result returned by [`CstEditDriver::delete`] and [`CstEditDriver::move_node`].
#[doc(hidden)]
#[derive(Debug, Clone, Default)]
pub struct DeleteOutcome {
    /// First token removed by the deletion, if any.
    pub deleted_first_token: Option<TokenId>,
    /// Comment hoisted from the deleted target, if any.
    pub hoisted: Option<HoistedComment>,
}

/// Format-specific step classification for RFC 6901 pointer resolution on a live CST.
#[doc(hidden)]
#[allow(dead_code)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PatchStep<'a> {
    /// Exact [`EditStep`].
    Exact(EditStep<'a>),
    /// Ambiguous numeric segment (array index or object key).
    IndexOrKey(usize),
}

/// Request passed to [`CstEditDriver::plan_patch`].
#[doc(hidden)]
#[allow(dead_code)]
#[derive(Debug, Clone, Copy)]
pub enum PatchReq<'a> {
    /// Leaf segment patch.
    Leaf {
        /// Path segment.
        seg: &'a str,
        /// Optional `(value, is_add)` payload.
        value: Option<(&'a ValueSpec, bool)>,
    },
    /// Replace operation.
    Replace {
        /// Final navigation step.
        last: Option<EditStep<'a>>,
        /// Replacement value.
        value: &'a ValueSpec,
    },
    /// Add operation.
    Add {
        /// Final navigation step.
        last: Option<EditStep<'a>>,
    },
    /// Remove operation.
    Remove {
        /// Final navigation step.
        last: Option<EditStep<'a>>,
    },
}

/// Format-specific CST patch plan returned by [`CstEditDriver::plan_patch`].
#[doc(hidden)]
#[allow(dead_code)]
#[derive(Debug, Clone)]
pub enum PatchPlan {
    /// Fall back to generic patch execution.
    Default,
    /// Replace `target` with a pre-formatted raw fragment.
    ReplaceRaw {
        /// Target node.
        target: NodeId,
        /// Raw syntax fragment.
        raw: String,
    },
    /// Apply a metadata/comment fact edit.
    SetFact(FactEdit),
    /// Remove a metadata/comment fact.
    DeleteFact(FactSelector),
    /// Reconcile an object container.
    ReconcileObject,
    /// Reconcile TOML array-of-tables nodes.
    ReconcileAot {
        /// Target table nodes.
        nodes: Vec<NodeId>,
    },
    /// Delete specific nodes and optionally follow with an add.
    DeleteNodes {
        /// Nodes to delete.
        nodes: Vec<NodeId>,
        /// True if an insertion follows deletion.
        then_add: bool,
    },
}

#[allow(dead_code)]
pub(crate) mod patch_caps {
    pub(crate) const SPECIAL_SEG: u8 = 1 << 0;
    pub(crate) const MULTI_STEP: u8 = 1 << 1;
    pub(crate) const MERGE_GUARDS: u8 = 1 << 2;
}

/// Format-specific CST editing backend consumed by `ops::edit::EditSession`.
#[doc(hidden)]
pub trait CstEditDriver: core::fmt::Debug + Sync {
    /// Parses `src` into a lossless [`CstTree`].
    fn parse(&self, src: SourceBuf) -> Result<CstTree, EditError>;
    /// Validates raw bytes under this driver's options.
    fn validate_bytes(&self, bytes: &[u8]) -> Result<(), EditError>;
    /// Projects `tree` into a [`TreeTape`], optional [`TreeFacts`], and [`TapeProvenance`].
    fn project_tape<'t>(
        &self,
        tree: &'t CstTree,
    ) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EditError>;
    /// Returns the root value [`NodeId`] inside `tree`.
    fn root_value_node(&self, tree: &CstTree) -> Option<NodeId>;
    /// Resolves one [`EditStep`] starting from `cur`.
    fn resolve_step(
        &self,
        tree: &mut CstTree,
        cur: NodeId,
        step: EditStep<'_>,
    ) -> Result<NodeId, EditError>;
    /// Resolves a logical path (`&[EditStep]`) starting from [`Self::root_value_node`].
    fn resolve_path(&self, tree: &mut CstTree, path: &[EditStep<'_>]) -> Result<NodeId, EditError> {
        resolve_path_mut(self, tree, path)
    }

    /// Resolves one [`EditStep`] for mutation, optionally unsharing YAML aliases.
    fn resolve_step_mut(
        &self,
        tree: &mut CstTree,
        cur: NodeId,
        step: EditStep<'_>,
        _allow_unshare: bool,
        _unshared: &mut Vec<UnshareEvent>,
    ) -> Result<NodeId, EditError> {
        self.resolve_step(tree, cur, step)
    }

    /// Resolves a [`TapeProvenance`] handle for mutation.
    fn resolve_provenance_mut(
        &self,
        tree: &mut CstTree,
        prov: TapeProvenance,
        _allow_unshare: bool,
        _unshared: &mut Vec<UnshareEvent>,
    ) -> Result<ChildId, EditError> {
        match prov {
            TapeProvenance::Direct(cid) => tree
                .is_child_reachable_from_root(cid)
                .then_some(cid)
                .ok_or(EditError::NotFound),
            _ => Err(EditError::InvalidTarget),
        }
    }

    /// Prepares `target` for a mutation of `kind`.
    fn prepare_mutation(
        &self,
        _tree: &mut CstTree,
        target: ChildId,
        _kind: MutationKind,
        _allow_unshare: bool,
        _unshared: &mut Vec<UnshareEvent>,
    ) -> Result<ChildId, EditError> {
        Ok(target)
    }

    /// Replaces the value at `target` with `value`.
    fn set(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _value: ValueSpec,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }
    /// Replaces the value at `target` with a validated raw syntax fragment.
    fn replace_raw(&self, tree: &mut CstTree, target: ChildId, raw: &str) -> Result<(), EditError> {
        self.set(tree, target, ValueSpec::Raw(raw.into()))
    }
    /// Inserts a member or item into `container` at `pos`.
    fn insert(
        &self,
        _tree: &mut CstTree,
        _container: ChildId,
        _pos: Position,
        _spec: InsertSpec,
    ) -> Result<NodeId, EditError> {
        Err(EditError::InvalidTarget)
    }
    /// Deletes `target`, applying `policy` to attached comments.
    fn delete(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EditError> {
        Err(EditError::InvalidTarget)
    }
    /// Renames the key at `target`.
    fn rename(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _new_key: &str,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }
    /// Reorders direct members of `container` according to `new_order`.
    fn reorder(
        &self,
        _tree: &mut CstTree,
        _container: ChildId,
        _new_order: &[usize],
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }
    /// Moves `src` into `dst_container` at `pos`, applying `policy` to attached comments.
    fn move_node(
        &self,
        _tree: &mut CstTree,
        _src: ChildId,
        _dst_container: ChildId,
        _pos: Position,
        _policy: CommentPolicy,
    ) -> Result<DeleteOutcome, EditError> {
        Err(EditError::LayoutConflict)
    }
    /// Sets a comment or metadata fact on `target`.
    fn set_fact(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _fact: FactEdit,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }
    /// Removes a comment or metadata fact from `target`.
    fn delete_fact(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _selector: FactSelector,
    ) -> Result<(), EditError> {
        Err(EditError::InvalidTarget)
    }
    /// Converts a flow container to block layout.
    fn flow_to_block(
        &self,
        _tree: &mut CstTree,
        _target: ChildId,
        _indent: usize,
        _tab: bool,
    ) -> Result<(), EditError> {
        Ok(())
    }
    /// Converts a block container to flow layout.
    fn block_to_flow(&self, _tree: &mut CstTree, _target: ChildId) -> Result<(), EditError> {
        Err(EditError::LayoutConflict)
    }
    /// Reflows indentation from the root container.
    fn reflow_root(
        &self,
        _tree: &mut CstTree,
        _indent: usize,
        _tab: bool,
    ) -> Result<(), EditError> {
        Ok(())
    }

    /// Projects `tree` preserving duplicate keys for patch/merge workflows.
    fn project_tape_all_keys<'t>(
        &self,
        tree: &'t CstTree,
    ) -> Result<(TreeTape<'t>, Option<TreeFacts>, Vec<TapeProvenance>), EditError> {
        self.project_tape(tree)
    }

    /// Returns patch capability flags for this driver.
    fn patch_caps(&self) -> u8 {
        0
    }

    /// Returns `true` when `prov` is protected against automatic 3-way merge mutation.
    fn is_merge_guarded(&self, _tree: &CstTree, _prov: TapeProvenance, _is_key: bool) -> bool {
        false
    }

    /// Returns `true` when `seg` addresses a format-virtual leaf (e.g. XML `#text` / `@attr`).
    fn is_virtual_leaf_seg(&self, _seg: &str) -> bool {
        false
    }

    /// Returns `true` when `nid` is a mutable map/object container.
    fn is_mutable_map_container(&self, tree: &CstTree, nid: NodeId) -> bool {
        matches!(
            tree.kind_of(nid),
            Some(SyntaxKind::OBJECT | SyntaxKind::MAPPING)
        ) || (tree.format() == FormatId::Hcl
            && matches!(tree.kind_of(nid), Some(SyntaxKind::ROOT | SyntaxKind(202))))
    }

    /// Returns `true` when `nid` is a sequence/array container.
    fn is_array_container(
        &self,
        tree: &CstTree,
        nid: NodeId,
        _last: Option<EditStep<'_>>,
        _add_key: Option<&str>,
    ) -> bool {
        matches!(
            tree.kind_of(nid),
            Some(SyntaxKind::ARRAY | SyntaxKind::SEQUENCE)
        )
    }

    /// Overrides pointer step classification for format-specific containers.
    fn patch_step_override<'s>(
        &self,
        _tree: &CstTree,
        _cur: NodeId,
        _seg: &'s str,
    ) -> Option<PatchStep<'s>> {
        None
    }

    /// Computes a format-specific [`PatchPlan`] for `req` at `nid`.
    fn plan_patch(
        &self,
        _tree: &CstTree,
        _nid: NodeId,
        _req: PatchReq<'_>,
    ) -> Result<PatchPlan, EditError> {
        Ok(PatchPlan::Default)
    }

    /// Extracts a standalone subtree document for 3-way merge fallback, if supported.
    fn extract_subtree_doc(
        &self,
        _tree: &CstTree,
        _nid: NodeId,
        _last: Option<EditStep<'_>>,
    ) -> Option<(Vec<u8>, bool)> {
        None
    }
}

/// Resolves a logical path from the root value node via `driver`.
pub(crate) fn resolve_path_mut<T: CstEditDriver + ?Sized>(
    driver: &T,
    tree: &mut CstTree,
    path: &[EditStep<'_>],
) -> Result<NodeId, EditError> {
    let mut cur = driver
        .root_value_node(tree)
        .ok_or(EditError::InvalidTarget)?;
    for &step in path {
        cur = driver.resolve_step(tree, cur, step)?;
    }
    Ok(cur)
}

#[allow(unused_macros)]
macro_rules! impl_driver_delegates {
    ($(fn $name:ident $(<$lt:lifetime>)? (&$s:ident $(, $a:ident : $t:ty)*) -> $r:ty = $b:expr;)*) => {$(
        fn $name $(<$lt>)? (&$s $(, $a: $t)*) -> $r { $b }
    )*};
}
#[allow(unused_imports)]
pub(crate) use impl_driver_delegates;

#[allow(unused_macros)]
macro_rules! define_kv_format_adapter {
    (@impl $fn_vis:vis, $adapter:ident, $opts:ty, $driver_const:ident, $driver_fn:ident, $default_opts:expr, $parse_fn:ident, $project_fn:ident $(, $root_fn:ident)?) => {
        /// Validates `src` under `opts`.
        $fn_vis fn validate_with_options(src: &[u8], opts: $opts) -> Result<(), EditError> {
            let tree = $parse_fn(SourceBuf::from_utf8(src.to_vec())?, opts)?;
            $project_fn(&tree, opts).map(|_| ())
        }
        $(
            /// Returns the root object [`NodeId`] inside this CST.
            #[must_use]
            $fn_vis fn $root_fn(tree: &CstTree) -> Option<NodeId> {
                tree.children_of(tree.root()).iter().find_map(|c| c.as_node())
            }
        )?
        /// Format CST adapter implementing byte-preserving edits and tape projection.
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
        pub struct $adapter { options: $opts }
        const $driver_const: $adapter = $adapter::new($default_opts);
        #[inline]
        #[allow(dead_code)]
        pub(crate) fn $driver_fn() -> &'static dyn CstEditDriver { &$driver_const }
        impl $adapter {
            /// Creates a CST adapter configured with `options`.
            #[inline]
            #[must_use]
            pub const fn new(options: $opts) -> Self { Self { options } }
            /// Returns this adapter's options.
            #[inline]
            #[must_use]
            pub const fn options(self) -> $opts { self.options }
        }
    };
    ($fn_vis:vis, $adapter:ident, $opts:ty, $driver_const:ident, $driver_fn:ident, $default_opts:expr, $parse_fn:ident, $project_fn:ident $(, $root_fn:ident)?) => {
        define_kv_format_adapter!(
            @impl $fn_vis,
            $adapter, $opts, $driver_const, $driver_fn, $default_opts, $parse_fn, $project_fn $(, $root_fn)?
        );
    };
    ($adapter:ident, $opts:ty, $driver_const:ident, $driver_fn:ident, $default_opts:expr, $parse_fn:ident, $project_fn:ident $(, $root_fn:ident)?) => {
        define_kv_format_adapter!(
            @impl pub,
            $adapter, $opts, $driver_const, $driver_fn, $default_opts, $parse_fn, $project_fn $(, $root_fn)?
        );
    };
}
#[allow(unused_imports)]
pub(crate) use define_kv_format_adapter;
