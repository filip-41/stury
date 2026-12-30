//! YAML 1.2 lossless Concrete Syntax Tree (CST) parser, tape projector, and byte-preserving
//! edit driver.

#![forbid(unsafe_code)]

/// Lossless YAML 1.2 CST parser, scalar codec, tape/facts projector, and edit driver.
#[doc(hidden)]
pub mod cst;
/// Streaming YAML 1.2 document and columnar batch writers.
#[doc(hidden)]
pub mod write;

use crate::model::diag::EditError;

/// YAML tag-resolution schema dialect for reader/writer configuration (`--yaml-schema`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
#[repr(u8)]
pub enum YamlSchema {
    /// YAML 1.2 Core Schema (default).
    #[default]
    Core = 0,
    /// YAML 1.2 JSON Schema.
    Json = 1,
    /// YAML 1.2 Failsafe Schema (all scalars remain strings).
    Failsafe = 2,
    /// Legacy YAML 1.1 compatibility schema.
    Yaml11 = 3,
}

impl YamlSchema {
    /// Encodes this schema dialect as a compact `u8` discriminant.
    #[inline]
    #[must_use]
    pub const fn to_u8(self) -> u8 {
        self as u8
    }

    /// Decodes a compact `u8` discriminant into a [`YamlSchema`], defaulting to [`Self::Core`].
    #[inline]
    #[must_use]
    pub const fn from_u8(code: u8) -> Self {
        match code {
            1 => Self::Json,
            2 => Self::Failsafe,
            3 => Self::Yaml11,
            _ => Self::Core,
        }
    }
}

#[cfg(feature = "cst")]
pub use cst::{parse_yaml_cst, project_yaml_tape};
pub use cst::{
    parse_yaml_to_tape, parse_yaml_to_tape_with_limits, parse_yaml_to_tape_with_limits_and_schema,
    parse_yaml_to_tape_with_limits_and_seed, parse_yaml_to_tape_with_schema,
    validate_yaml_with_limits, validate_yaml_with_limits_and_schema,
};
#[cfg(feature = "__columnar")]
pub use write::YamlBatchWriter;
pub use write::{YamlWriteOptions, YamlWriter};

/// Validates raw UTF-8 bytes as YAML 1.2 without allocating a CST.
pub fn validate(src: &[u8]) -> Result<(), EditError> {
    cst::validate_yaml_with_depth(src, 128)
}
