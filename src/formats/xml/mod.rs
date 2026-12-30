//! XML 1.0 + Namespaces lossless Concrete Syntax Tree (CST) parser, direct zero-CST
//! `TreeTape` parser, tape projector, and byte-preserving edit driver.

#![forbid(unsafe_code)]

/// Lossless XML 1.0 + Namespaces CST parser, tape/facts projector, namespace fixup pass, and
/// edit driver.
#[doc(hidden)]
pub mod cst;
#[cfg(feature = "fmt-sheet")]
pub(crate) mod scan;
mod tape;
/// Streaming XML 1.0 + Namespaces document and columnar batch writers.
#[doc(hidden)]
pub mod write;

use crate::model::diag::EditError;

#[cfg(feature = "cst")]
pub use cst::{parse_xml_cst, project_xml_tape};
#[cfg(feature = "schema-validate")]
pub(crate) use tape::parse_xml_to_tape_with_limits_offset;
pub use tape::{
    XmlMixedMode, XmlReadOptions, parse_xml_tape_with_options, parse_xml_to_tape,
    parse_xml_to_tape_with_depth, validate_xml, validate_xml_with_depth,
};
pub(crate) use tape::{parse_xml_to_tape_with_depth_offset, validate_xml_with_depth_offset};
#[cfg(feature = "__columnar")]
pub use write::XmlBatchWriter;
pub use write::{XmlWriteOptions, XmlWriter};

/// Validates raw UTF-8 bytes as well-formed, namespace-valid XML 1.0.
pub fn validate(src: &[u8]) -> Result<(), EditError> {
    validate_xml(src)
}
