//! Lossless Concrete Syntax Tree (CST) core, encoding-preserving offset mapping, 4-zone trivia
//! ownership, batched editing, and shared container layout engines.

#![forbid(unsafe_code)]

/// Format-neutral edit driver trait and edit specification types.
#[doc(hidden)]
pub mod driver;
/// Batched CST mutation engine, provenance handles, and minimal-diff renderer.
#[doc(hidden)]
pub mod editor;
pub(crate) mod helpers;
/// Shared structural edit errors and container layout engines.
#[doc(hidden)]
pub mod layout;
/// Encoding-preserving source buffers, UTF-16/BOM offset maps, and synthetic arenas.
#[doc(hidden)]
pub mod source;
/// Compact flat-slab Concrete Syntax Tree representation and linear builder.
#[doc(hidden)]
pub mod tree;
/// Four-zone comment ownership classification and interior-only layout queries.
#[doc(hidden)]
pub mod trivia;

pub use editor::TextEdit;
#[allow(unused_imports)]
pub(crate) use editor::{BatchEditor, CommitStats};
#[doc(hidden)]
pub use editor::{TapeProvenance, apply_edits};
pub use layout::EditError;
#[allow(unused_imports)]
pub(crate) use layout::{BlockIndentInfo, DelimitedFlow, IndentedBlock, QuoteStyle};
#[doc(hidden)]
pub use layout::{RefusalGroup, ScalarEdit};
#[allow(unused_imports)]
pub(crate) use source::SyntheticArena;
#[doc(hidden)]
pub use source::{OffsetMap, SpanRef};
pub use source::{SourceBuf, SourceEncoding};
#[allow(unused_imports)]
pub(crate) use tree::{
    CONTAINER_INDEX_THRESHOLD, ContainerHashIndex, IndexKeyKind, TRIVIA_OVERFLOW_SENTINEL,
    TriviaOverflow,
};
pub use tree::{ChildId, CstTree, NodeId, TokenId};
#[doc(hidden)]
pub use tree::{CstBuilder, CstNode, CstToken, TriviaKind, TriviaPiece, node_flags, token_flags};
pub use trivia::CommentPolicy;
#[allow(unused_imports)]
pub(crate) use trivia::{
    CommentEditor, CommentStyle, LeadingSplit, TrailingSplit, classify_inline_trailing,
    classify_item_leading, detect_indent, detect_newline_style, detect_newline_style_opt,
    is_multiline_interior,
};

pub use crate::model::format::FormatId;

/// Format-neutral syntax node kind tag stored on [`CstNode`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[repr(transparent)]
pub struct SyntaxKind(pub u16);

impl SyntaxKind {
    /// Document root wrapper.
    pub const ROOT: Self = Self(0);
    /// Key-value object container.
    pub const OBJECT: Self = Self(1);
    /// Key-value mapping container.
    pub const MAPPING: Self = Self(2);
    /// Ordered array container.
    pub const ARRAY: Self = Self(3);
    /// Ordered sequence container.
    pub const SEQUENCE: Self = Self(4);
    /// Key-value object member.
    pub const MEMBER: Self = Self(5);
    /// Key-value mapping entry.
    pub const ENTRY: Self = Self(6);
    /// Array or sequence element item.
    pub const ITEM: Self = Self(7);
    /// Scalar wrapper node.
    pub const SCALAR: Self = Self(8);
    /// XML document root.
    pub const XML_DOCUMENT: Self = Self(9);
    /// XML element (`<tag>...</tag>` or `<tag/>`).
    pub const XML_ELEMENT: Self = Self(10);
    /// XML opening start tag (`<tag ...>`).
    pub const XML_OPEN_TAG: Self = Self(11);
    /// XML closing end tag (`</tag>`).
    pub const XML_CLOSE_TAG: Self = Self(12);
    /// XML self-closing tag (`<tag .../>`).
    pub const XML_EMPTY_TAG: Self = Self(13);
    /// XML attribute (`name="value"`).
    pub const XML_ATTR: Self = Self(14);
    /// XML character data text node.
    pub const XML_TEXT: Self = Self(15);
    /// XML CDATA section node.
    pub const XML_CDATA: Self = Self(16);
    /// XML processing instruction node.
    pub const XML_PI: Self = Self(18);
    /// XML DOCTYPE declaration node.
    pub const XML_DOCTYPE: Self = Self(19);
    /// YAML document node.
    pub const YAML_DOCUMENT: Self = Self(20);
    /// YAML alias node (`*anchor`).
    pub const YAML_ALIAS: Self = Self(21);
    /// YAML merge key entry (`<<: ...`).
    pub const YAML_MERGE_KEY: Self = Self(22);
    /// YAML directive (`%YAML`, `%TAG`).
    pub const YAML_DIRECTIVE: Self = Self(23);

    /// Returns `true` for collection containers (`OBJECT`, `MAPPING`, `ARRAY`, `SEQUENCE`).
    #[inline]
    #[must_use]
    pub const fn is_collection(self) -> bool {
        matches!(
            self,
            Self::OBJECT | Self::MAPPING | Self::ARRAY | Self::SEQUENCE
        )
    }

    /// Returns `true` for key-value member/entry or sequence item wrappers.
    #[inline]
    #[must_use]
    pub const fn is_entry_or_item(self) -> bool {
        matches!(
            self,
            Self::MEMBER | Self::ENTRY | Self::ITEM | Self::YAML_MERGE_KEY
        )
    }
}

/// Leaf token kind tag stored on [`CstToken`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[repr(transparent)]
pub struct TokenKind(pub u8);

impl TokenKind {
    /// End-of-file sentinel carrying trailing file trivia.
    pub const EOF: Self = Self(0);
    /// Structural delimiter or punctuation.
    pub const PUNCT: Self = Self(1);
    /// Identifier or markup name.
    pub const IDENT: Self = Self(2);
    /// Quoted string literal.
    pub const STRING: Self = Self(3);
    /// Numeric literal.
    pub const NUMBER: Self = Self(4);
    /// Boolean literal.
    pub const BOOL: Self = Self(5);
    /// Null literal.
    pub const NULL: Self = Self(6);
    /// Unquoted or block scalar token.
    pub const SCALAR: Self = Self(7);
    /// XML text payload token.
    pub const TEXT: Self = Self(8);
    /// XML CDATA token.
    pub const CDATA: Self = Self(9);
    /// XML processing instruction token.
    pub const PI: Self = Self(11);
    /// XML DOCTYPE token.
    pub const DOCTYPE: Self = Self(12);
    /// YAML anchor token.
    pub const ANCHOR: Self = Self(13);
    /// YAML alias token.
    pub const ALIAS: Self = Self(14);
    /// YAML tag token.
    pub const TAG: Self = Self(15);
    /// Format directive token.
    pub const DIRECTIVE: Self = Self(16);
    /// Significant indentation token.
    pub const INDENT: Self = Self(17);
    /// Significant newline token.
    pub const NEWLINE: Self = Self(18);
}

pub use crate::model::diag::CstLimitError;
