//! TOML 1.0/1.1 lossless Concrete Syntax Tree (CST) parser, `TreeTape`/`TreeFacts` projector,
//! byte-preserving edit driver, and streaming writer (`no_std + alloc`, `#![forbid(unsafe_code)]`).

#![forbid(unsafe_code)]

#[cfg(feature = "cst")]
mod edit;
mod parse;
#[cfg(feature = "cst")]
mod project;
mod scalar;
mod tape;
pub(crate) mod write;

use crate::model::DEFAULT_MAX_DEPTH;
#[cfg(feature = "cst")]
use crate::model::cst::driver::CstEditDriver;
#[cfg(feature = "cst")]
use crate::model::cst::{SyntaxKind, TokenKind};

#[cfg(feature = "cst")]
pub use edit::TomlCstAdapter;
#[cfg(feature = "cst")]
pub(crate) use parse::parse_toml_cst_with_limits_offset;
#[cfg(feature = "cst")]
pub use parse::{parse_toml_cst, parse_toml_cst_with_limits, parse_toml_cst_with_spec};
pub use parse::{validate, validate_with_spec};
#[cfg(feature = "cst")]
pub use project::project_toml_tape;
#[doc(hidden)]
pub use scalar::{
    TomlDateTime, TomlDateTimeKind, TomlNumber, parse_toml_datetime, parse_toml_number,
};
pub(crate) use tape::parse_toml_tape_with_options_offset;
pub(crate) use tape::validate_with_options_offset;
pub use tape::{parse_toml_tape, parse_toml_tape_with_options, validate_with_options};
pub use write::{TomlWriter, write_toml};

/// TOML-specific CST syntax node kind for a standard `[table]` header and its owned entries.
#[cfg(feature = "cst")]
pub(crate) const SK_TABLE_SECTION: SyntaxKind = SyntaxKind(100);
/// TOML-specific CST syntax node kind for an `[[array.of.tables]]` header and its owned entries.
#[cfg(feature = "cst")]
pub(crate) const SK_ARRAY_TABLE_SECTION: SyntaxKind = SyntaxKind(101);
/// TOML-specific CST syntax node kind for a `[a.b]` or `[[a.b]]` header wrapper.
#[cfg(feature = "cst")]
pub(crate) const SK_HEADER: SyntaxKind = SyntaxKind(102);
/// TOML-specific CST syntax node kind for a simple or dotted key path (`a.b."c"`).
#[cfg(feature = "cst")]
pub(crate) const SK_KEY_PATH: SyntaxKind = SyntaxKind(103);
/// TOML-specific CST syntax node kind wrapping one segment inside [`SK_KEY_PATH`] (`meta` = segment index).
#[cfg(feature = "cst")]
pub(crate) const SK_KEY_SEG: SyntaxKind = SyntaxKind(104);

/// TOML-specific token flag for multiline double-quoted (`"""..."""`) or single-quoted (`'''...'''`).
#[cfg(feature = "cst")]
pub(crate) const TF_MULTILINE: u8 = 1 << 6;
/// TOML-specific token flag for date/time/datetime temporal literals.
#[cfg(feature = "cst")]
pub(crate) const TF_TEMPORAL: u8 = 1 << 7;

/// Token kind used for TOML bare/quoted keys and temporal values (mapped onto core [`TokenKind`]).
#[cfg(feature = "cst")]
pub(crate) const TK_DATETIME: TokenKind = TokenKind::SCALAR;

/// TOML specification version governing 1.0 vs 1.1 syntax rules and emitter output.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum TomlSpec {
    /// Strict TOML 1.0 (single-line inline tables without trailing commas, mandatory datetime seconds,
    /// no `\e`/`\xHH` escapes).
    V1_0,
    /// TOML 1.1 (multiline inline tables with trailing commas, optional datetime seconds,
    /// `\e` and `\xHH` escapes).
    #[default]
    V1_1,
}

impl TomlSpec {
    /// Returns `true` for [`TomlSpec::V1_1`].
    #[inline]
    #[must_use]
    pub const fn is_v11(self) -> bool {
        matches!(self, Self::V1_1)
    }
}

/// Resource limits enforced during TOML CST parsing and semantic projection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TomlLimits {
    /// Maximum nesting depth of tables, arrays, and inline tables.
    pub max_depth: usize,
    /// Maximum logical DOM nodes created during parsing/projection (`0` = unlimited).
    pub max_nodes: usize,
}

impl Default for TomlLimits {
    #[inline]
    fn default() -> Self {
        Self {
            max_depth: DEFAULT_MAX_DEPTH,
            max_nodes: 0,
        }
    }
}

/// Options governing direct TOML tape parsing and validation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TomlParseOptions {
    /// TOML specification version (`V1_0` or `V1_1`).
    pub spec: TomlSpec,
    /// Depth and node budget limits.
    pub limits: TomlLimits,
}

#[cfg(feature = "cst")]
const TOML_DRIVER_V11: TomlCstAdapter = TomlCstAdapter::new(TomlSpec::V1_1);

/// Returns the default TOML 1.1 [`CstEditDriver`] for `ops::edit::EditSession`.
#[cfg(feature = "cst")]
#[allow(dead_code)]
#[inline]
pub(crate) fn toml_driver() -> &'static dyn CstEditDriver {
    &TOML_DRIVER_V11
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(feature = "cst")]
    use crate::model::cst::source::SourceBuf;

    #[test]
    fn toml_v10_rejects_v11_only_constructs_and_v11_accepts() {
        let v11_cases: &[&[u8]] = &[
            b"t = {\n  a = 1,\n}\n", // multiline inline table + trailing comma
            b"t = { a = 1, }\n",     // trailing comma in inline table
            b"tm = 12:30\n",         // datetime/time omitting seconds
            b"esc = \"\\e\"\n",      // \e escape
            b"hex = \"\\x41\"\n",    // \xHH escape
        ];
        let v10_opts = TomlParseOptions {
            spec: TomlSpec::V1_0,
            limits: TomlLimits::default(),
        };
        let v11_opts = TomlParseOptions {
            spec: TomlSpec::V1_1,
            limits: TomlLimits::default(),
        };
        for &src in v11_cases {
            assert!(
                validate_with_spec(src, TomlSpec::V1_0).is_err(),
                "V1_0 must reject {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                parse_toml_tape_with_options(src, &v10_opts).is_err(),
                "tape V1_0 must reject {:?}",
                core::str::from_utf8(src)
            );
            #[cfg(feature = "cst")]
            assert!(
                TomlCstAdapter::new(TomlSpec::V1_0)
                    .parse(SourceBuf::from_utf8(src.to_vec()).unwrap())
                    .is_err(),
                "driver V1_0 must reject {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                validate_with_spec(src, TomlSpec::V1_1).is_ok(),
                "V1_1 must accept {:?}",
                core::str::from_utf8(src)
            );
            assert!(
                parse_toml_tape_with_options(src, &v11_opts).is_ok(),
                "tape V1_1 must accept {:?}",
                core::str::from_utf8(src)
            );
        }
    }

    #[cfg(feature = "cst")]
    #[test]
    fn single_pass_cst_matches_tape_semantics_and_preserves_bytes() {
        let valid_cases: &[&[u8]] = &[
            b"# banner\r\na.b = 1 # inline\r\n[sec]\r\n\"k\" = [ # open\r\n  1, # one\r\n  { x = 2, }, # v1.1\r\n]\r\n[[items]]\r\nname = 'ok'\r\n",
            b"t = { a.b = 1, a.c = 2 }\n",
            b"k = [1 , 2]\n",
            b"[a]\n[a.b]\nx = 0x10\n",
        ];
        for &src in valid_cases {
            let tree =
                parse_toml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).expect("valid cst");
            let rendered = tree.render();
            assert_eq!(rendered.as_slice(), src, "lossless CST round-trip mismatch");
            let (cst_tape, _, _) = project_toml_tape(&tree).expect("project");
            let direct_tape = parse_toml_tape(src).expect("direct tape");
            assert_eq!(cst_tape.nodes().len(), direct_tape.nodes().len());
            validate(src).expect("validate");
        }

        let invalid_semantic: &[&[u8]] = &[
            b"a = 1\na = 2\n",
            b"a = 1\n\"\\u0061\" = 2\n",
            b"[a]\nx = 1\n[a]\ny = 2\n",
            b"a = { b = 1 }\n[a.c]\nd = 2\n",
            b"[a.b]\nx = 1\n[a]\nb.y = 2\n",
            b"[[a]]\nx = 1\n[a]\ny = 2\n",
        ];
        for &src in invalid_semantic {
            assert!(
                parse_toml_cst(SourceBuf::from_utf8(src.to_vec()).unwrap()).is_err(),
                "single-pass CST must reject {:?}",
                core::str::from_utf8(src)
            );
            assert!(validate(src).is_err());
            assert!(parse_toml_tape(src).is_err());
        }
    }
}
