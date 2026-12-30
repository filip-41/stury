//! HCL2 lossless Concrete Syntax Tree (CST) parser, `TreeTape`/`TreeFacts` projector,
//! byte-preserving edit driver, and streaming writer (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

mod edit;
mod parse;
mod project;
mod scalar;
pub(crate) mod write;

use crate::model::DEFAULT_MAX_DEPTH;
use crate::model::cst::SyntaxKind;
use crate::model::cst::driver::CstEditDriver;

pub use edit::{HclAlignmentPolicy, HclCstAdapter};
#[doc(hidden)]
pub use parse::{HclFastEdit, fast_edit};
pub use parse::{parse_hcl_cst, parse_hcl_cst_with_limits, validate};
pub(crate) use parse::{parse_hcl_cst_with_limits_offset, validate_with_limits_offset};
pub use project::project_hcl_tape;
pub use write::{HclWriter, write_hcl};

/// HCL2 CST syntax node kind for a body attribute (`name = expr`).
#[doc(hidden)]
pub const SK_ATTR: SyntaxKind = SyntaxKind(201);
/// HCL2 CST syntax node kind for a block (`type "lbl1" lbl2 { ... }`).
#[doc(hidden)]
pub const SK_BLOCK: SyntaxKind = SyntaxKind(202);
/// HCL2 CST syntax node kind for a heredoc literal (`<<EOF ... EOF` or `<<-EOF ... EOF`).
#[doc(hidden)]
pub const SK_HEREDOC: SyntaxKind = SyntaxKind(204);
/// HCL2 CST syntax node kind for a general HCL2 expression (traversal, call, operator, `for`).
#[doc(hidden)]
pub const SK_EXPR: SyntaxKind = SyntaxKind(205);
/// HCL2 CST syntax node kind wrapping a block type or label segment (`meta` = segment index).
pub(crate) const SK_BLOCK_SEG: SyntaxKind = SyntaxKind(206);

/// Token flag marking an indented (`<<-DELIM`) heredoc token.
pub(crate) const TF_HEREDOC_INDENTED: u8 = 1 << 6;
/// Token flag marking a string or heredoc containing live `${...}` / `%{...}` templates.
pub(crate) const TF_TEMPLATE: u8 = 1 << 7;

/// Resource limits enforced during HCL2 CST parsing and projection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HclLimits {
    /// Maximum nesting depth of blocks, objects, tuples, expressions, and templates.
    pub max_depth: usize,
    /// Maximum logical nodes created during parsing/projection (`0` = unlimited).
    pub max_nodes: usize,
}

impl Default for HclLimits {
    #[inline]
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_MAX_DEPTH,
            max_nodes: 0,
        }
    }
}

const HCL_DRIVER: HclCstAdapter = HclCstAdapter::new(HclAlignmentPolicy::MinimalDiff);

/// Returns the default HCL2 [`CstEditDriver`] for `ops::edit::EditSession`.
#[allow(dead_code)]
#[inline]
pub(crate) fn hcl_driver() -> &'static dyn CstEditDriver {
    &HCL_DRIVER
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::string::String;

    #[test]
    fn hcl2_quoted_template_does_not_leak_depth_and_requires_heredoc_eol() {
        // Sequential quoted literals inside `${...}` must pop depth on each closing `"`.
        let mut src = String::from("x = \"${join(\",\", [");
        for i in 0..32 {
            if i > 0 {
                src.push_str(", ");
            }
            src.push_str("\"v\"");
        }
        src.push_str("])}\"\n");
        let tight = HclLimits {
            max_depth: 8,
            max_nodes: 0,
        };
        validate_with_limits_offset(src.as_bytes(), tight)
            .expect("sequential quoted strings in template must not leak depth");

        // Heredoc closing marker requires a trailing newline per existing HCL conformance contract.
        assert!(
            validate_with_limits_offset(b"msg = <<EOF\nhello\nEOF", HclLimits::default()).is_err()
        );
        validate_with_limits_offset(b"msg = <<EOF\nhello\nEOF\n", HclLimits::default())
            .expect("heredoc closing marker with trailing newline must be valid");
    }
}
