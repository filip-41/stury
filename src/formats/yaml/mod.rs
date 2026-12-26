//! YAML 1.2 lossless Concrete Syntax Tree (CST) parser, tape projector, and byte-preserving
//! edit driver.

#![forbid(unsafe_code)]

/// Lossless YAML 1.2 CST parser, scalar codec, tape/facts projector, and edit driver.
pub mod cst;
/// Streaming YAML 1.2 document and columnar batch writers.
pub mod write;

use crate::model::diag::EditError;

pub use cst::parse_yaml_to_tape;
#[cfg(feature = "cst")]
pub use cst::{parse_yaml_cst, project_yaml_tape};
#[cfg(feature = "__columnar")]
pub use write::YamlBatchWriter;
pub use write::{YamlSchema, YamlWriteOptions, YamlWriter};

/// Validates raw UTF-8 bytes as YAML 1.2 without allocating a CST.
pub fn validate(src: &[u8]) -> Result<(), EditError> {
    cst::validate_yaml_with_depth(src, 128)
}
