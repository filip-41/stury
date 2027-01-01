//! Shared Layer-3 structured diagnostic types for declarative validation (`check { ... }`,
//! `shape`, and format/query diagnostics; `#![forbid(unsafe_code)]`, `no_std + alloc`).

#![forbid(unsafe_code)]

use alloc::string::String;
use alloc::vec::Vec;
use core::fmt;

/// Capacity, index-space, or encoding error returned during format parsing, CST construction,
/// or editing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum CstLimitError {
    /// Source buffer exceeds 4 GiB (`u32::MAX`).
    SourceTooLarge,
    /// Token length exceeds `MAX_SCALAR_LEN` (`2 GiB - 1`).
    TokenTooLarge,
    /// Synthetic edit arena exceeds 4 GiB (`u32::MAX`).
    SyntheticArenaTooLarge,
    /// Node count exceeds 31-bit `ChildId` node space.
    NodeLimitExceeded,
    /// Token count exceeds 31-bit `ChildId` token space.
    TokenLimitExceeded,
    /// Child slab length exceeds `u32::MAX`.
    ChildLimitExceeded,
    /// Trivia slab or overflow table exceeds `u32::MAX`.
    TriviaLimitExceeded,
    /// Invalid UTF-16 input (odd byte count or unpaired surrogate).
    InvalidUtf16,
    /// Invalid UTF-8 input.
    InvalidUtf8,
    /// Container nesting depth exceeded limit.
    DepthExceeded,
    /// Unbalanced CST builder node nesting.
    UnbalancedTree,
}

impl fmt::Display for CstLimitError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::SourceTooLarge => "source buffer exceeds 4 GiB CST limit",
            Self::TokenTooLarge => "token span exceeds 2 GiB - 1 CST limit",
            Self::SyntheticArenaTooLarge => "synthetic arena exceeds 4 GiB CST limit",
            Self::NodeLimitExceeded => "CST node count exceeds index limit",
            Self::TokenLimitExceeded => "CST token count exceeds index limit",
            Self::ChildLimitExceeded => "CST child slab exceeds index limit",
            Self::TriviaLimitExceeded => "CST trivia slab exceeds index limit",
            Self::InvalidUtf16 => "invalid UTF-16 byte stream",
            Self::InvalidUtf8 => "invalid UTF-8 byte stream",
            Self::DepthExceeded => "nesting depth limit exceeded",
            Self::UnbalancedTree => "unbalanced CST builder node stack",
        })
    }
}

impl core::error::Error for CstLimitError {}

/// High-level refusal category explaining why a structural edit was rejected.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum RefusalGroup {
    /// Target format cannot represent the value, name, comment, or root shape.
    FormatImpossible,
    /// Edit conflicts with indentation, block emptiness, or container layout rules.
    LayoutConflict,
    /// Mutating a shared YAML alias/anchor target without unsharing is refused.
    AliasUnshare,
    /// Target node is protected by a formula or computed expression.
    FormulaProtected,
}

/// Format-neutral error returned by text/config parsers, CST layout operations, and structural
/// edits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum EditError {
    /// Value cannot be spelled in the target format.
    UnspellableValue,
    /// Invalid identifier, element, or attribute name.
    BadName,
    /// Comment text violates XML lexical rules (e.g. `--`).
    BadXmlComment,
    /// Markup formats cannot represent an empty element array.
    EmptyMarkupArray,
    /// Disallowed root node shape for the target format.
    RootShape,
    /// Mutation would silently unshare a YAML alias/anchor.
    AliasUnshare,
    /// Edit conflicts with indentation or block-layout invariants.
    LayoutConflict,
    /// Target node is protected by a formula.
    FormulaProtected,
    /// Post-edit output failed verification.
    InvalidResult,
    /// Underlying slab, nesting, or encoding limit exceeded.
    Limit(CstLimitError),
    /// Invalid target node for the requested operation.
    InvalidTarget,
    /// Key, attribute, or child index not found.
    NotFound,
    /// Source document contains syntax errors.
    SyntaxError,
    /// XML `DOCTYPE` contains forbidden entity declarations or parameter-entity references.
    ForbiddenXmlEntity,
}

impl EditError {
    /// Returns the [`RefusalGroup`] for refusal-class errors, or `None` otherwise.
    #[inline]
    #[must_use]
    pub const fn refusal_group(self) -> Option<RefusalGroup> {
        match self {
            Self::UnspellableValue
            | Self::BadName
            | Self::BadXmlComment
            | Self::EmptyMarkupArray
            | Self::RootShape => Some(RefusalGroup::FormatImpossible),
            Self::LayoutConflict => Some(RefusalGroup::LayoutConflict),
            Self::AliasUnshare => Some(RefusalGroup::AliasUnshare),
            Self::FormulaProtected => Some(RefusalGroup::FormulaProtected),
            Self::InvalidResult
            | Self::Limit(_)
            | Self::InvalidTarget
            | Self::NotFound
            | Self::SyntaxError
            | Self::ForbiddenXmlEntity => None,
        }
    }
}

impl From<CstLimitError> for EditError {
    #[inline]
    fn from(err: CstLimitError) -> Self {
        Self::Limit(err)
    }
}

impl fmt::Display for EditError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Limit(e) => write!(f, "CST limit error: {e}"),
            other => f.write_str(match other {
                Self::UnspellableValue => "value cannot be spelled in target format",
                Self::BadName => "invalid identifier or markup name",
                Self::BadXmlComment => "invalid XML comment text",
                Self::EmptyMarkupArray => "markup format cannot represent an empty array",
                Self::RootShape => "disallowed root shape for target format",
                Self::AliasUnshare => {
                    "edit would unshare a YAML alias/anchor (pass --edit-anchors on CLI, or edit_anchors: true in MCP, to unshare and edit independently)"
                }
                Self::LayoutConflict => "edit conflicts with container layout",
                Self::FormulaProtected => "target is protected by a formula",
                Self::InvalidResult => "edit produced an invalid document",
                Self::InvalidTarget => "invalid edit target node",
                Self::NotFound => "target member or index not found",
                Self::SyntaxError => "syntax error in source document",
                Self::ForbiddenXmlEntity => {
                    "XML DOCTYPE entity declarations are forbidden (XXE/entity-expansion protection)"
                }
                Self::Limit(_) => "",
            }),
        }
    }
}

impl core::error::Error for EditError {
    fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
        match self {
            Self::Limit(e) => Some(e),
            _ => None,
        }
    }
}

/// Byte length of the line break (`\r\n` -> 2, `\n`/`\r` -> 1) at `src[i]`.
#[allow(dead_code)]
#[inline]
pub(crate) fn eol_len(src: &[u8], i: usize) -> usize {
    1 + usize::from(src[i] == b'\r' && src.get(i + 1) == Some(&b'\n'))
}

/// Maximum significant digits allowed in base-8 / base-16 to decimal conversion (1024 bits hex).
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml"))]
#[allow(dead_code)]
pub(crate) const MAX_RADIX_DIGITS: usize = 256;

/// Converts an unsigned base-`base` (`8` or `16`) ASCII digit slice into decimal ASCII bytes.
#[cfg(any(feature = "fmt-json", feature = "fmt-yaml"))]
#[allow(dead_code)]
pub(crate) fn radix_to_decimal(src: &[u8], base: u32, out: &mut Vec<u8>) -> Result<(), EditError> {
    if src.is_empty() {
        return Err(EditError::SyntaxError);
    }
    let mut first_nz = src.len();
    for (i, &b) in src.iter().enumerate() {
        let d = crate::model::hex_nibble(b);
        if u32::from(d) >= base {
            return Err(EditError::SyntaxError);
        }
        if d != 0 && first_nz == src.len() {
            first_nz = i;
            if src.len() - first_nz > MAX_RADIX_DIGITS {
                return Err(EditError::Limit(CstLimitError::TokenTooLarge));
            }
        }
    }
    if first_nz == src.len() {
        out.push(b'0');
        return Ok(());
    }
    const LIMB_BASE: u64 = 1_000_000_000;
    let mut limbs = alloc::vec![0u32];
    for &b in &src[first_nz..] {
        let d = crate::model::hex_nibble(b);
        let mut carry = u64::from(d);
        for limb in &mut limbs {
            let v = u64::from(*limb) * u64::from(base) + carry;
            (*limb, carry) = ((v % LIMB_BASE) as u32, v / LIMB_BASE);
        }
        if carry > 0 {
            limbs.push(carry as u32);
        }
    }
    let mut s = alloc::format!("{}", limbs.pop().unwrap_or(0));
    for limb in limbs.into_iter().rev() {
        use core::fmt::Write;
        let _ = write!(s, "{limb:09}");
    }
    out.extend_from_slice(s.as_bytes());
    Ok(())
}

/// Canonicalizes an ASCII decimal literal into `(is_neg, significant_digits, base10_exp)`.
#[allow(dead_code)]
pub(crate) fn canonical_decimal(raw: &[u8]) -> Option<(bool, Vec<u8>, i128)> {
    let s = core::str::from_utf8(raw).ok()?;
    let (neg, body) = match s.as_bytes().first()? {
        b'-' => (true, &s[1..]),
        b'+' => (false, &s[1..]),
        _ => (false, s),
    };
    let (mantissa, exp_str) = body
        .find(['e', 'E'])
        .map_or((body, None), |p| (&body[..p], Some(&body[p + 1..])));
    let (int_part, frac_part) = mantissa
        .find('.')
        .map_or((mantissa, ""), |p| (&mantissa[..p], &mantissa[p + 1..]));
    if (int_part.is_empty() && frac_part.is_empty())
        || !int_part.bytes().all(|b| b.is_ascii_digit())
        || !frac_part.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    let mut digits = Vec::with_capacity(int_part.len() + frac_part.len());
    digits.extend_from_slice(int_part.as_bytes());
    digits.extend_from_slice(frac_part.as_bytes());
    let Some(start) = digits.iter().position(|&b| b != b'0') else {
        if let Some(es) = exp_str {
            let eb = es.strip_prefix(['+', '-']).unwrap_or(es);
            if eb.is_empty() || !eb.bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
        }
        return Some((false, Vec::new(), 0));
    };
    let end = digits.iter().rposition(|&b| b != b'0')? + 1;
    let exp = exp_str
        .map_or(Some(0i128), |es| es.parse::<i128>().ok())?
        .checked_sub(frac_part.len() as i128)?
        .checked_add((digits.len() - end) as i128)?;
    Some((neg, digits[start..end].to_vec(), exp))
}

/// Severity of a declarative `check { ... }` finding.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SqSeverity {
    /// `assert` or `shape` validation error.
    Error,
    /// `warn` advisory finding.
    Warning,
}

impl SqSeverity {
    /// Canonical lowercase severity label (`"error"` or `"warning"`).
    #[inline]
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Error => "error",
            Self::Warning => "warning",
        }
    }
}

impl fmt::Display for SqSeverity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Source provenance location attached to a finding or returned by `loc()`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqLoc {
    /// Byte offset in the source document.
    pub offset: usize,
    /// Byte length of the source span.
    pub length: usize,
    /// Optional 1-based line number (text formats).
    pub line: Option<usize>,
    /// Optional 1-based column number (text formats).
    pub column: Option<usize>,
    /// Format label (`"json"`, `"yaml"`, `"xml"`, `"peg"`, etc.).
    pub format: Option<String>,
    /// Source filename if known.
    pub file: Option<String>,
}

/// Structured finding emitted by `check { assert/warn }` or `shape` validation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SqFinding {
    /// Finding severity.
    pub severity: SqSeverity,
    /// Human-readable message.
    pub message: String,
    /// Optional source location provenance.
    pub loc: Option<SqLoc>,
}

/// Aggregated result of running `check_sq_doc` / `check { ... }`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SqCheckResult {
    /// All emitted findings in evaluation order.
    pub findings: Vec<SqFinding>,
    /// Count of `Error`-severity findings.
    pub error_count: usize,
    /// Count of `Warning`-severity findings.
    pub warning_count: usize,
}

impl SqCheckResult {
    /// Aggregates `findings` and tallies `error_count` and `warning_count`.
    #[must_use]
    pub fn from_findings(findings: Vec<SqFinding>) -> Self {
        let error_count = findings
            .iter()
            .filter(|f| f.severity == SqSeverity::Error)
            .count();
        let warning_count = findings.len() - error_count;
        Self {
            findings,
            error_count,
            warning_count,
        }
    }

    /// Appends a single [`SqFinding`], updating severity counters.
    #[inline]
    pub fn push(&mut self, finding: SqFinding) {
        match finding.severity {
            SqSeverity::Error => self.error_count += 1,
            SqSeverity::Warning => self.warning_count += 1,
        }
        self.findings.push(finding);
    }

    /// Returns `true` when zero `Error`-severity findings were recorded.
    #[inline]
    #[must_use]
    pub const fn is_ok(&self) -> bool {
        self.error_count == 0
    }
}

/// Implements `Error`, `From<IoError>`, optional `From<CompressError>`, and `From<Self> for SourceError`.
#[allow(unused_macros)]
macro_rules! impl_format_error_boilerplate {
    ($err:path, source_name = $source:literal $(, compress = $ce:path)? $(, io_eof = $eof:expr)? $(, extra_source_kinds = { $($ep:pat => $ek:expr),* $(,)? })? $(,)?) => {
        $crate::model::diag::impl_format_error_boilerplate!(@inner $err, $source, [yes], [$($ce)?], [$($eof)?], [$($($ep => $ek,)*)?]);
    };
    ($err:path, source_name = $source:literal, no_invalid_arg $(, io_eof = $eof:expr)? $(, extra_source_kinds = { $($ep:pat => $ek:expr),* $(,)? })? $(,)?) => {
        $crate::model::diag::impl_format_error_boilerplate!(@inner $err, $source, [], [], [$($eof)?], [$($($ep => $ek,)*)?]);
    };
    (@inner $err:path, $source:literal, [$($has_inv:ident)?], [$($ce:path)?], [$($eof:expr)?], [$($ep:pat => $ek:expr,)*]) => {
        impl core::error::Error for $err {
            fn source(&self) -> Option<&(dyn core::error::Error + 'static)> {
                match self { Self::Io(e) => Some(e), _ => None }
            }
        }
        impl From<$crate::host::IoError> for $err {
            #[inline]
            fn from(err: $crate::host::IoError) -> Self {
                match err {
                    $crate::host::IoError::OutOfMemory => Self::OutOfMemory,
                    $($crate::host::IoError::UnexpectedEof => $eof,)?
                    other => Self::Io(other),
                }
            }
        }
        $(impl From<$ce> for $err {
            #[inline]
            fn from(err: $ce) -> Self {
                type _CE = $ce;
                match err {
                    _CE::Corrupt(m) => Self::Corrupt(m),
                    _CE::Unsupported(m) => Self::Unsupported(m),
                    _CE::OutOfMemory => Self::OutOfMemory,
                }
            }
        })?
        impl From<$err> for $crate::model::SourceError {
            fn from(err: $err) -> Self {
                use $crate::model::SourceErrorKind;
                type _E = $err;
                let kind = match &err {
                    _E::Cancelled => SourceErrorKind::Cancelled,
                    _E::OutOfMemory => SourceErrorKind::OutOfMemory,
                    _E::Io(e) => SourceErrorKind::Io(*e),
                    _E::Unsupported(_) => SourceErrorKind::Unsupported,
                    _E::Corrupt(_) => SourceErrorKind::Corrupt,
                    $(_E::InvalidArgument(_) => { let _ = stringify!($has_inv); SourceErrorKind::InvalidArgument },)?
                    $($ep => $ek,)*
                };
                Self::new($source, kind, alloc::format!("{err}"))
            }
        }
    };
}

/// Defines the standard 6-variant columnar format error enum + `Display` + boilerplate impls.
#[allow(unused_macros)]
macro_rules! define_standard_columnar_error {
    ($(#[$meta:meta])* $vis:vis enum $name:ident, label = $label:literal $(, compress = $ce:path)? $(,)?) => {
        $(#[$meta])*
        #[derive(Debug, Clone, PartialEq, Eq)]
        #[non_exhaustive]
        $vis enum $name {
            /// Underlying [`crate::host::ReadAt`] or [`crate::host::ByteWrite`] I/O failure.
            Io($crate::host::IoError),
            /// Malformed, truncated, or out-of-bounds container metadata, page, or compressed stream.
            Corrupt(&'static str),
            /// Valid format feature unsupported by this implementation or disabled by Cargo features.
            Unsupported(&'static str),
            /// Allocation failed or input exceeded configured memory/decompression safety limits.
            OutOfMemory,
            /// Caller supplied an invalid projection index, predicate column, or option.
            InvalidArgument(&'static str),
            /// Operation was aborted cooperatively via [`crate::host::CancelToken`].
            Cancelled,
        }
        impl core::fmt::Display for $name {
            fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                match self {
                    Self::Io(e) => write!(f, concat!($label, " I/O error: {}"), e),
                    Self::Corrupt(m) => write!(f, concat!("corrupt ", $label, " data: {}"), m),
                    Self::Unsupported(m) => write!(f, concat!("unsupported ", $label, " feature: {}"), m),
                    Self::OutOfMemory => f.write_str(concat!($label, " allocation failed or exceeded limit")),
                    Self::InvalidArgument(m) => write!(f, concat!("invalid ", $label, " argument: {}"), m),
                    Self::Cancelled => f.write_str(concat!($label, " read cancelled")),
                }
            }
        }
        $crate::model::diag::impl_format_error_boilerplate!($name, source_name = $label $(, compress = $ce)?);
    };
}

#[allow(unused_imports)]
pub(crate) use {define_standard_columnar_error, impl_format_error_boilerplate};

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::{format, vec};

    #[test]
    fn sq_diag_types_tally_and_format() {
        assert_eq!(format!("{}", SqSeverity::Error), "error");
        assert_eq!(format!("{}", SqSeverity::Warning), "warning");

        let loc = SqLoc {
            offset: 12,
            length: 4,
            line: Some(2),
            column: Some(5),
            format: Some(String::from("json")),
            file: Some(String::from("cfg.json")),
        };
        let mut res = SqCheckResult::from_findings(vec![SqFinding {
            severity: SqSeverity::Warning,
            message: String::from("deprecated key"),
            loc: Some(loc),
        }]);
        assert!(res.is_ok());
        assert_eq!((res.error_count, res.warning_count), (0, 1));

        res.push(SqFinding {
            severity: SqSeverity::Error,
            message: String::from("missing required field"),
            loc: None,
        });
        assert!(!res.is_ok());
        assert_eq!((res.error_count, res.warning_count), (1, 1));
    }
}
